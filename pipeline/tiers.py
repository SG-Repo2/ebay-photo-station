"""Tier assignment: spend agent effort proportional to item value.
Tier 0 lot       group photo -> lot triage only, flags singles >= threshold
Tier 1 quick     est < $15   -> identifier+comps+draft in ONE pass, no QA agent
Tier 2 standard  $15-$75     -> identifier, comps, pricing, writer (QA optional)
Tier 3 full      > $75, serial / graded / pressbook -> all six agents incl QA
Thresholds are sean's to tune; defaults below.
"""
FLAG_THRESHOLD_USD = 15
TIER2_MIN, TIER3_MIN = 15, 75

def assign_tier(item_type, est_value_usd=None, attributes=None):
    a = attributes or {}
    if item_type.startswith("lot"):
        return 0
    if a.get("serial_number") or a.get("graded"):
        return 3
    if est_value_usd is None:
        return 2  # unknown value: standard until comps say otherwise
    if est_value_usd >= TIER3_MIN:
        return 3
    if est_value_usd >= TIER2_MIN:
        return 2
    return 1

TIER_AGENTS = {
    0: ["00-lot-triage"],
    1: ["01-identifier", "02-comps", "04-listing-writer"],  # single-pass in practice
    2: ["01-identifier", "02-comps", "03-pricing", "04-listing-writer"],
    3: ["01-identifier", "02-comps", "03-pricing", "04-listing-writer", "05-qa", "06-publisher"],
}
