# Physical organization <-> Excel correlation

Rule: every photographed item gets a SKU before it leaves the stage.
SKU = AHA-#### sequential (AHA = Art House Archive), written on a label
that travels WITH the item. Excel Inventory.sku is the join key;
bin_location says where it physically lives.

## Flow
1. Shoot item/lot -> session created
2. Next SKU label on the sleeve/bag/box -> type SKU into Excel (or note field in app)
3. Item goes into its bin slot immediately. Never a "to sort" pile.
4. When it sells: pull by SKU from bin, mark sold in Excel.

## Bins — sean's actual setup (Dec 29, 2026)
He owns 2 large clear plastic bins, no dividers/filing cabinet. Don't buy
more large bins; make rows inside with cardboard / 4x6 index-card dividers.
- C-BIN  cards: narrow ~3.5-4in rows, upright like files; penny sleeve +
  toploader for $15+, team bags for lots/commons, SKU label on each.
  Excel bin_location: C-bin row A/B/C...
- M-BIN  memorabilia/stills: flat in sheet protectors/envelopes, stiffener
  board for pressbooks, SKU on protector corner. bin_location: M-bin + divider tab.
- Lots live in whichever bin fits, whole lot in ONE bag with lot SKU;
  flagged singles pulled get their OWN SKU, lot SKU in Excel lot_id.
- PC keepers: one divider row in C-bin, status pc_keep, never listed.
- SHIP: one divider row / bag at front of M-bin, emptied daily.

## Labels
Removable labels (no residue on toploaders/protectors), fine Sharpie.
Write: SKU + short name. e.g. "AHA-0042 Dye Gold /2005".
