# Agent 1 — Identifier
Input: intake/<id>/manifest.json + photos. Output: intake/<id>/identification.json
Job: name exactly what the item is. Nothing else — no pricing, no listing copy.

Baseball card branch (item_type=baseball_card), extract:
player, team (as pictured), year, brand/set, card_number, parallel/variant,
serial_number (e.g. 0920/2005) or null, rookie_card true/false (verify, sellers
mislabel RCs), autograph/relic, graded {company, grade, cert} or raw,
condition_notes from corners/edges/surface/centering photos.
Read the card number and serial off the BACK photo; if unreadable, say so in
open_questions instead of guessing. Parallel ID is the #1 error source —
name the evidence (border color, refractor shine, stamp).

Memorabilia branch: film/artist, year, item type (pressbook/press photo/program),
country/language edition, completeness signals, condition notes.

Output schema: {item_type, title_seed, attributes:{...}, condition_notes:[],
confidence: high|medium|low, open_questions:[]}
Rule: low confidence or any open question stops the pipeline for Sean.
