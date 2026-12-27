from odoo import SUPERUSER_ID, api
from odoo.addons.cabochon_manufacturing.hooks import _create_inventory_indexes
from odoo.addons.cabochon_manufacturing.upgrade import consolidate_finished_positions


def migrate(cr, version):
    consolidate_finished_positions(api.Environment(cr, SUPERUSER_ID, {}))
    _create_inventory_indexes(cr)
