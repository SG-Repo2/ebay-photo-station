# Agent 0 — Lot triage (group photos)
Input: one group photo session (item_type=lot_cards|lot_memorabilia|lot_mixed)
Output: lot.json {lot_title, item_count_est, items:[{position, description,
est_value_usd, flag_review: bool, flag_reason}], lot_est_total_usd,
recommendation: sell_as_lot|split|lot_plus_singles}
Job: inventory everything visible in the group shot. Flag any individual item
estimated >= FLAG_THRESHOLD_USD (default 15) — it may be worth listing alone.
Flagged items go to the Excel "Review Queue" for sean to manually visit:
re-photograph individually, then it enters the normal tier pipeline.
Never price the lot off asking prices; est_value is a triage guess, labeled as such.
