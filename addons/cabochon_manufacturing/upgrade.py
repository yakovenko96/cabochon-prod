"""Explicit, auditable consolidation of pre-index finished stock on upgrade."""

import os
from collections import defaultdict

from odoo.addons.cabochon_base.internal import INTERNAL
from odoo.exceptions import UserError


def consolidate_finished_positions(env):
    lots = env["cabochon.stone.lot"].search([
        ("location_id.code", "=", "finished"), ("state", "=", "available"),
        ("is_defect_lot", "=", False), ("is_return_loss_lot", "=", False),
    ], order="id")
    groups = defaultdict(list)
    for lot in lots:
        groups[(lot.location_id.id, lot.company_id.id, lot.color_id.id, lot.stone_size_id.id,
                lot.shape_id.id, lot.form_type_id.id)].append(lot)
    duplicates = [group for group in groups.values() if len(group) > 1]
    if not duplicates:
        return
    if os.environ.get("CABOCHON_CONSOLIDATE_FINISHED") != "1":
        raise UserError("Найдены одинаковые готовые позиции. После проверки копии разрешите их объединение параметром -ConsolidateFinishedStock.")
    for group in duplicates:
        if len({lot.standard_weight_g for lot in group}) != 1:
            raise UserError("У одинаковых готовых позиций различается эталонный вес. Требуется отдельное решение до обновления.")
        if any(lot.owner_employee_id or lot.reserved_request_id or lot.current_weight_g < 0 for lot in group):
            raise UserError("Объединение готовых позиций с владельцем, резервом или отрицательным остатком запрещено.")
    for group in duplicates:
        target = group[0]
        for source in group[1:]:
            weight = source.current_weight_g
            source.with_context(cabochon_inventory_movement=INTERNAL).write({
                "current_weight_g": 0, "state": "consumed", "consolidated_into_id": target.id,
            })
            target.with_context(cabochon_inventory_movement=INTERNAL).write({
                "current_weight_g": target.current_weight_g + weight,
            })
            note = f"Объединение готовых позиций при обновлении: мешок {source.id} → позиция {target.id}. Старые карточки и движения сохранены."
            common = {"kind": "correction", "source_location_id": target.location_id.id,
                      "destination_location_id": target.location_id.id, "company_id": target.company_id.id,
                      "note": note}
            env["cabochon.manufacturing.movement"].create([
                {**common, "lot_id": source.id, "weight_g": -weight},
                {**common, "lot_id": target.id, "weight_g": weight},
            ])
    # The following migration creates a SQL index and must see the ORM writes.
    env.flush_all()
