# Agent 3 — Pricing
Input: identification.json + comps.json. Output: pricing.json
Job: Buy It Now + Best Offer floor, shipping method/weight.
Cards under ~$20: eBay Standard Envelope economics; consider lot/bundle
instead of single listing if median < $5. Graded/serial/low-pop: price at
top of range. Memorabilia: anchor near median exact, watcher-offer plan if slow.
Output: {bin_usd, offer_floor_usd, shipping:{method,weight_oz,buyer_pays_usd},
rationale, bundle_suggestion or null}
