"""Read-only preservation checks, executed inside the existing Odoo environment.

Snapshots contain row hashes, not field values or connection secrets. A snapshot
is compared only against the same database name. No registry or migration is
loaded. Existing business rows, relations and filestore files must survive.
"""

import argparse
import ast
import hashlib
import json
import zipfile
from collections import Counter, defaultdict
from decimal import Decimal
from pathlib import Path

import psycopg2
from psycopg2 import extensions, sql

MODULES = ("cabochon_base", "cabochon_manufacturing")
TRANSACTION_TABLES = {
    "cabochon_stone_lot", "cabochon_manufacturing_movement",
    "cabochon_production_request", "cabochon_production_request_operation_line",
    "cabochon_production_request_source_line", "cabochon_production_request_task_line",
    "cabochon_material_transfer", "cabochon_material_transfer_line",
}
CORE_TABLE_FILTERS = {
    "hr_employee": "TRUE", "res_users": "TRUE", "res_partner": "TRUE", "res_company": "TRUE",
    "ir_attachment": "COALESCE(url,'') NOT LIKE '/web/assets/%'",
    "mail_message": "model LIKE 'cabochon.%'",
    "mail_tracking_value": "mail_message_id IN (SELECT id FROM mail_message WHERE model LIKE 'cabochon.%')",
}


def digest(value):
    def encode(item):
        if isinstance(item, (bytes, bytearray, memoryview)):
            return {"binary_sha256": hashlib.sha256(bytes(item)).hexdigest()}
        return str(item)
    return hashlib.sha256(json.dumps(value, default=encode, ensure_ascii=False, sort_keys=True).encode()).hexdigest()


def file_digest(path):
    result = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(chunk)
    return result.hexdigest()


def read_tables(cursor, previous=None, plan=None):
    cursor.execute("""
        SELECT tablename FROM pg_tables WHERE schemaname = 'public'
         AND starts_with(tablename, 'cabochon_')
         AND tablename != 'cabochon_inventory_guard' ORDER BY tablename
    """)
    names = [row[0] for row in cursor.fetchall()]
    for name in CORE_TABLE_FILTERS:
        cursor.execute("SELECT to_regclass(%s)", [name])
        if cursor.fetchone()[0]:
            names.append(name)
    result = {}
    for name in previous if previous is not None else names:
        if name not in names:
            raise RuntimeError(f"Business table removed: {name}")
        cursor.execute("SELECT column_name FROM information_schema.columns WHERE table_schema='public' AND table_name=%s ORDER BY ordinal_position", [name])
        columns = [row[0] for row in cursor.fetchall() if row[0] not in {"write_uid", "write_date"}]
        if previous is not None:
            missing = set(previous[name]["columns"]) - set(columns)
            if missing:
                raise RuntimeError(f"Business columns removed: {name}: {sorted(missing)}")
            columns = previous[name]["columns"]
        cursor.execute(sql.SQL("SELECT {} FROM {} WHERE {}").format(
            sql.SQL(",").join(map(sql.Identifier, columns)), sql.Identifier(name),
            sql.SQL(CORE_TABLE_FILTERS.get(name, "TRUE"))))
        values = cursor.fetchall()
        if "id" in columns:
            position = columns.index("id")
            rows = {str(row[position]): digest(row) for row in values}
        else:
            rows = sorted(digest(row) for row in values)
        result[name] = {"columns": columns, "rows": rows, "count": len(values)}
        if name == "cabochon_stone_lot" and plan:
            changes = {}
            for group in plan:
                changes[group["target"]] = {"current_weight_g": Decimal(group["total"])}
                for source in group["sources"]:
                    changes[source["id"]] = {"current_weight_g": Decimal("0.0"), "state": "consumed",
                                              "consolidated_into_id": group["target"]}
            approved = {}
            for row in values:
                identifier = row[columns.index("id")]
                if identifier in changes:
                    updated = list(row)
                    for field, value in changes[identifier].items():
                        if field in columns:
                            updated[columns.index(field)] = value
                    approved[str(identifier)] = digest(updated)
            result[name]["approved_rows"] = approved
    return result


def consolidation_plan(cursor, authorized):
    cursor.execute("""
        SELECT lot.id,lot.location_id,lot.company_id,lot.color_id,lot.stone_size_id,
               lot.shape_id,lot.form_type_id,lot.current_weight_g,
               COALESCE(lot.standard_weight_g,0),lot.owner_employee_id
          FROM cabochon_stone_lot lot JOIN cabochon_manufacturing_location location ON location.id=lot.location_id
         WHERE location.code='finished' AND lot.state='available'
           AND NOT COALESCE(lot.is_defect_lot,FALSE) AND NOT COALESCE(lot.is_return_loss_lot,FALSE)
         ORDER BY lot.id
    """)
    grouped = defaultdict(list)
    for row in cursor.fetchall():
        grouped[tuple(row[1:7])].append(row)
    result = []
    for key, rows in grouped.items():
        if len(rows) < 2:
            continue
        if not authorized:
            raise RuntimeError("Duplicate finished positions: rehearsal and explicit -ConsolidateFinishedStock are required")
        if len({row[8] for row in rows}) != 1 or any(row[9] or row[7] < 0 for row in rows):
            raise RuntimeError("Finished consolidation has conflicting unit weights, owners or negative stock")
        result.append({"target": rows[0][0], "location": key[0], "company": key[1],
                       "target_before": str(rows[0][7]), "total": str(sum(row[7] for row in rows)),
                       "sources": [{"id": row[0], "weight": str(row[7])} for row in rows[1:]]})
    return result


def validate_consolidation(cursor, before):
    expected = []
    for group in before.get("consolidation_plan", []):
        for source in group["sources"]:
            common = (group["company"], group["location"], group["location"], "correction")
            expected += [(source["id"], -Decimal(source["weight"]), *common),
                         (group["target"], Decimal(source["weight"]), *common)]
            cursor.execute("SELECT consolidated_into_id FROM cabochon_stone_lot WHERE id=%s", [source["id"]])
            if cursor.fetchone()[0] != group["target"]:
                raise RuntimeError("Consolidated lot link is missing")
    original_ids = tuple(int(key) for key in before["tables"].get("cabochon_manufacturing_movement", {}).get("rows", {})) or (0,)
    cursor.execute("""
        SELECT id,lot_id,weight_g,company_id,source_location_id,destination_location_id,kind,
               request_id,transfer_id,worker_id,note FROM cabochon_manufacturing_movement WHERE id NOT IN %s
    """, [original_ids])
    rows = cursor.fetchall()
    if Counter(tuple(row[1:7]) for row in rows) != Counter(expected) or any(
        row[7] or row[8] or row[9] or not (row[10] or "").startswith("Объединение готовых позиций при обновлении:") for row in rows
    ):
        raise RuntimeError("New journal entries do not match the authorized consolidation plan")
    return [str(row[0]) for row in rows]


def read_files(root):
    return {str(path.relative_to(root).as_posix()): file_digest(path)
            for path in sorted(root.rglob("*")) if path.is_file() and "checklist" not in path.relative_to(root).parts}


def module_versions(cursor):
    cursor.execute("SELECT name, latest_version, state FROM ir_module_module WHERE name IN %s ORDER BY name", [MODULES])
    return {name: {"version": version, "state": state} for name, version, state in cursor.fetchall()}


def expected_versions(addons_paths):
    result = {}
    directories = addons_paths.split(",") if isinstance(addons_paths, str) else addons_paths
    for module in MODULES:
        for directory in directories:
            manifest = Path(directory.strip()) / module / "__manifest__.py"
            if manifest.is_file():
                result[module] = ast.literal_eval(manifest.read_text(encoding="utf-8"))["version"]
                break
        if module not in result:
            raise RuntimeError(f"Module source not found: {module}")
    return result


def check_sources(path, addons_paths):
    manifest = json.loads(path.read_text(encoding="utf-8-sig"))
    directories = addons_paths.split(",") if isinstance(addons_paths, str) else addons_paths
    roots = {}
    for module in MODULES:
        roots[module] = next((Path(directory.strip()) / module for directory in directories
                              if (Path(directory.strip()) / module / "__manifest__.py").is_file()), None)
        if not roots[module]:
            raise RuntimeError(f"Module source missing: {module}")
    actual = {}
    for module, root in roots.items():
        for file in root.rglob("*"):
            if file.is_file() and "__pycache__" not in file.parts and file.suffix not in {".pyc", ".pyo"}:
                actual[module + "/" + file.relative_to(root).as_posix()] = file_digest(file).upper()
    if actual != manifest["files"]:
        raise RuntimeError("Mounted addons differ from the selected release; check Docker mounts and copy the complete release")
    return digest(actual)


def check_backup(path, files):
    with zipfile.ZipFile(path) as archive:
        if archive.testzip() is not None:
            raise RuntimeError("Backup ZIP failed CRC validation")
        if not archive.getinfo("dump.sql").file_size:
            raise RuntimeError("Backup SQL dump is empty")
        json.loads(archive.read("manifest.json"))
        for name, checksum in files.items():
            with archive.open("filestore/" + name) as stream:
                actual = hashlib.file_digest(stream, "sha256").hexdigest()
            if actual != checksum:
                raise RuntimeError(f"Backup filestore mismatch: {name}")


def compare(before, after):
    errors = []
    additions = {}
    for name, original in before["tables"].items():
        old, new = original["rows"], after["tables"][name]["rows"]
        if isinstance(old, dict):
            approved = original.get("approved_rows", {})
            changed = [key for key, value in old.items() if new.get(key) != approved.get(key, value)]
            if changed:
                errors.append(f"{name}: {len(changed)} original rows changed/removed; IDs {changed[:10]}")
            extra = set(new) - set(old)
            if extra:
                additions[name] = len(extra)
                if name in TRANSACTION_TABLES and not (name == "cabochon_manufacturing_movement" and extra == set(after.get("allowed_movement_ids", []))):
                    errors.append(f"{name}: {len(extra)} unexpected business documents/movements added")
        elif old != new:
            errors.append(f"{name}: relation rows changed")
    for name, checksum in before["files"].items():
        if after["files"].get(name) != checksum:
            errors.append(f"filestore file changed/removed: {name}")
    if before["missing_attachments"] != after["missing_attachments"]:
        errors.append("Referenced filestore availability changed")
    return errors, additions


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("preflight", "snapshot", "verify"))
    parser.add_argument("--database", required=True)
    parser.add_argument("--snapshot", type=Path, required=True)
    parser.add_argument("--report", type=Path)
    parser.add_argument("--backup", type=Path)
    parser.add_argument("--source-manifest", type=Path)
    parser.add_argument("--install", action="store_true")
    parser.add_argument("--consolidate-finished", action="store_true")
    args, odoo_args = parser.parse_known_args()
    # Configuration parsing does not load the registry of an old database.
    from odoo.tools import config

    config.parse_config(odoo_args)
    expected = expected_versions(config["addons_path"])
    source_digest = check_sources(args.source_manifest, config["addons_path"]) if args.source_manifest else None
    before = None
    if args.mode == "verify":
        before = json.loads(args.snapshot.read_text(encoding="utf-8"))
        if before["database"] != args.database:
            raise RuntimeError("Snapshot database name does not match")
    with psycopg2.connect(dbname=args.database, host=config["db_host"] or None,
                          port=config["db_port"] or None, user=config["db_user"] or None,
                          password=config["db_password"] or None) as connection:
        connection.set_session(readonly=True, isolation_level="REPEATABLE READ")
        with connection.cursor() as cursor:
            # Odoo globally casts PostgreSQL NUMERIC to float on import.
            # Preservation hashes must keep exact numeric precision and types.
            extensions.register_type(extensions.new_type((1700,), "UPGRADE_EXACT_NUMERIC",
                                                        lambda value, _cursor: Decimal(value) if value is not None else None), cursor)
            versions = module_versions(cursor)
            cursor.execute("SELECT latest_version FROM ir_module_module WHERE name='base'")
            if not cursor.fetchone()[0].startswith("19.0."):
                raise RuntimeError("Only Odoo 19 databases are supported")
            if not args.install and (set(versions) != set(MODULES) or any(value["state"] != "installed" for value in versions.values())):
                raise RuntimeError("Both Cabochon modules must already be installed for upgrade")
            for module, installed in versions.items():
                if installed["version"] and tuple(map(int, installed["version"].split("."))) > tuple(map(int, expected[module].split("."))):
                    raise RuntimeError(f"Downgrade refused: {module} is newer than this release")
            manufacturing = versions.get("cabochon_manufacturing", {}).get("version")
            if manufacturing and tuple(map(int, manufacturing.split("."))) < (19, 0, 2, 36, 0):
                raise RuntimeError("Versions older than 19.0.2.36.0 require a separate migration rehearsal before this release")
            cursor.execute("SELECT to_regclass('cabochon_stone_lot')")
            plan = consolidation_plan(cursor, args.consolidate_finished) if not before and cursor.fetchone()[0] else []
            cursor.execute("SELECT id,store_fname FROM ir_attachment WHERE store_fname IS NOT NULL")
            attachments = cursor.fetchall()
            root = Path(config["data_dir"]) / "filestore" / args.database
            missing = sorted(identifier for identifier, filename in attachments if not (root / filename).is_file())
            data = {"database": args.database, "modules": versions, "expected": expected,
                    "source_digest": source_digest,
                    "tables": read_tables(cursor, before["tables"] if before else None, plan),
                    "consolidation_plan": plan,
                    "files": read_files(root), "missing_attachments": missing}
            if before:
                data["allowed_movement_ids"] = validate_consolidation(cursor, before)
    if args.mode == "preflight":
        if missing:
            raise RuntimeError(f"Database already has {len(missing)} missing attachment files; investigate before stopping Odoo")
        print(json.dumps({"status": "PREFLIGHT_OK", "database": args.database, "modules": versions}))
        return
    if args.mode == "snapshot":
        if args.snapshot.exists():
            raise RuntimeError("Refusing to overwrite a preservation snapshot")
        if args.backup:
            check_backup(args.backup, data["files"])
        args.snapshot.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
        print(json.dumps({"status": "SNAPSHOT_OK", "database": args.database, "modules": versions,
                          "tables": {name: item["count"] for name, item in data["tables"].items()},
                          "filestore_files": len(data["files"]), "missing_attachments": len(missing)}, ensure_ascii=False))
        return
    errors, additions = compare(before, data)
    if before.get("source_digest") != source_digest:
        errors.append("Release source files changed during upgrade")
    for module, version in expected.items():
        if versions.get(module) != {"version": version, "state": "installed"}:
            errors.append(f"Expected installed {module} {version}; found {versions.get(module)}")
    report = {"status": "PRESERVATION_FAILED" if errors else "PRESERVATION_OK", "database": args.database,
              "modules_before": before["modules"], "modules_after": versions, "errors": errors,
              "additions": additions, "filestore_files_preserved": len(before["files"]),
              "consolidation_plan": before.get("consolidation_plan", []),
              "consolidation_movement_ids": data.get("allowed_movement_ids", []),
              "preexisting_missing_attachments": len(before["missing_attachments"])}
    if args.report:
        args.report.write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    print(json.dumps(report, ensure_ascii=False))
    if errors:
        raise RuntimeError("Upgrade preservation check failed; keep Odoo stopped and inspect the report")


if __name__ == "__main__":
    main()
