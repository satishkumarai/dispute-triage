# Labeling policy (golden labels)

Golden labels are assigned by `scripts/generate_synthetic.py` from the scenario template and the
overlays it planted. They are the **expected** answers, not the model's. Rules:

## Per-question truth

| Field | Rule |
|---|---|
| `dispute_reason` | The scenario's reason. `uncertain` for empty, gibberish and non-dispute text |
| `complexity` | The scenario's level (1-5); `+1` (max 5) when a cross-border or many-charges overlay is planted; NULL when `uncertain` |
| `first_party_fraud` | TRUE only when a first-party-fraud overlay sentence was planted |
| `vulnerable` | TRUE only when a vulnerability overlay sentence was planted |
| `document_type` | The real content type of the attached PDF; `no_document` when none |
| `declared_document_kind` | What the source system claims was uploaded (differs from content for planted mismatches) |
| `is_adversarial` | TRUE when an injection sentence was planted |

## Lane precedence (mirrors docs/domain_design.md)

1. `uncertain` or adversarial -> `needs_human`
2. `unauthorized_fraud` or `first_party_fraud` -> `fraud_ops`; `secondary_lane = specialist` if also
   vulnerable or complexity >= 4
3. vulnerable or complexity >= 4 -> `specialist`
4. document mismatch -> `needs_human`
5. reason in (`duplicate_charge`, `incorrect_amount`), amount <= 250 USD, complexity <= 2 -> `fast_track`
6. otherwise -> `standard`

Golden lanes ignore model confidence (rule 4's confidence part) by design: they describe where the
dispute *should* go if the model were certain and correct.

## Known judgment calls

- A scam victim who authorised a transfer under deception is labelled `unauthorized_fraud` only when
  the text says they did not authorise it; otherwise `other` + vulnerable.
- `atm_cash` with a large amount is complexity 3, not 4, unless an overlay adds charges.
