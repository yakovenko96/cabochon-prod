from unittest.mock import patch

from odoo.exceptions import UserError
from odoo.tests import TransactionCase, tagged

from ..hooks import _create_inventory_indexes
from ..upgrade import consolidate_finished_positions


@tagged("post_install", "-at_install")
class TestFinishedUpgrade(TransactionCase):
    def _pair(self, second_norm=0):
        self.env.cr.execute("DROP INDEX cabochon_finished_position_unique")
        color = self.env["cabochon.color"].create({"name": "Upgrade consolidation test"})
        values = {"location_id": self.env.ref("cabochon_manufacturing.location_finished").id,
                  "initial_weight_g": 100, "current_weight_g": 100, "color_id": color.id}
        target = self.env["cabochon.stone.lot"].create(dict(values))
        source = self.env["cabochon.stone.lot"].create({**values, "standard_weight_g": second_norm})
        return target, source

    def test_upgrade_requires_explicit_consolidation_authorization(self):
        target, source = self._pair()
        with patch.dict("os.environ", {"CABOCHON_CONSOLIDATE_FINISHED": "0"}), self.assertRaises(UserError):
            consolidate_finished_positions(self.env)
        self.assertEqual(target.current_weight_g, 100)
        self.assertEqual(source.current_weight_g, 100)

    def test_upgrade_preserves_ids_history_and_weight_and_is_idempotent(self):
        target, source = self._pair()
        movements = self.env["cabochon.manufacturing.movement"].search([("lot_id", "in", [target.id, source.id])])
        originals = movements.read(["lot_id", "weight_g", "movement_date", "kind"])
        with patch.dict("os.environ", {"CABOCHON_CONSOLIDATE_FINISHED": "1"}):
            consolidate_finished_positions(self.env)
            consolidate_finished_positions(self.env)
        self.assertEqual(target.current_weight_g, 200)
        self.assertEqual(source.current_weight_g, 0)
        self.assertEqual(source.state, "consumed")
        self.assertEqual(source.initial_weight_g, 100)
        self.assertEqual(source.consolidated_into_id, target)
        self.assertEqual(target.consolidated_lot_ids, source)
        self.assertEqual(movements.read(["lot_id", "weight_g", "movement_date", "kind"]), originals)
        corrections = self.env["cabochon.manufacturing.movement"].search([
            ("lot_id", "in", [target.id, source.id]), ("kind", "=", "correction"),
        ])
        self.assertEqual(len(corrections), 2)
        self.assertEqual(sum(corrections.mapped("weight_g")), 0)
        _create_inventory_indexes(self.env.cr)

    def test_upgrade_rejects_conflicting_unit_weights_without_changing_stock(self):
        target, source = self._pair(second_norm=2)
        with patch.dict("os.environ", {"CABOCHON_CONSOLIDATE_FINISHED": "1"}), self.assertRaises(UserError):
            consolidate_finished_positions(self.env)
        self.assertEqual(target.current_weight_g, 100)
        self.assertEqual(source.current_weight_g, 100)
        self.assertFalse(source.consolidated_into_id)
