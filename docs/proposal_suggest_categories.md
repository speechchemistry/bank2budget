# Proposal: automatic category suggestions

## Problem

Each month, the converted statements (standard CSV format) are combined into one
file and every row needs a value in the `Category` column. Filling this in by
hand is currently the bottleneck in the monthly budget review.

Mistakes in categorisation also distort the budget analysis. In particular,
transfers between our own accounts should be categorised `financial service`
on *both* sides so that they net to zero. When one side is left blank, or the
two sides fall in different months or tax years, the category shows a large
apparent outflow.

## Evidence that this is very automatable

A quick experiment on real data trained a simple lookup on every categorised
row before a held-out month, then predicted that month:

| Method | Correct | Wrong | No match |
|---|---|---|---|
| Exact same `Transaction_description` + `Account` seen before | ~77% | <1% | – |
| Same normalised payee + `Account` | ~15% | <1% | – |
| Never seen before | – | – | ~6% |
| **Total** | **~93%** | **~1%** | **~6%** |

Without `financial service` rows (which are very repetitive), about 85% were
correct, a few percent wrong and about 10% unmatched. The errors were payees
that genuinely get used for more than one category.

About half of the OPay transfers include a free-text note typed at payment
time, which is the last `|`-separated field of `Transaction_description`
(e.g. a few words saying what the payment was for). These notes are a strong
signal for the rows that history can't match.

A trained ML classifier is not worth it at this data size. A lookup table is as
accurate and much easier to understand and debug.

## Proposed design

A new R script, `scripts/suggest_categories.R`, runs on a combined
standard-format CSV after the per-bank converters.

### Inputs
- `input` (positional): a single standard-format CSV to fill in, or `-` to read
  it from stdin, as in `convert_single_bank_statement_to_new_format.R`. It can
  cover more than one month, and some rows may already have a category.
- `--history`: one or more past standard-format CSVs with categories filled in.

"History" below means the categorised rows in the `--history` files, plus any
rows in the input that already have a category. Machine-filled rows count too:
the whole output is reviewed and corrected before it is used as history (see
Output).

### Duplicate rows
The input and history can overlap, e.g. when the input covers several months
or two history files share a month. Each row gets an ID made from `Account`,
`Month`, `Year` and `Original_statement_row_number`, which identifies a row in a
given account's statement for that month. Rows with the same ID are the same
transaction:

- **Within the history files:** counted once.
- **In both the input and history:** the history copy is ignored for counting
  and pairing, so the transaction isn't counted twice or paired with itself. If
  the input row has an empty `Category` and the history copy has one, that
  category is used (step 0 below).
- **Within the input itself:** all copies are still output (no data is ever
  deleted), but they're counted and paired as one, and each copy gets a note.

Whenever duplicates are found, a warning on stderr says how many there were,
in which files, and what was done with them.

**ID clash check.** Rows that share an ID should also have the same `Day`,
`Transaction_description` and `Debit_positive_amount_in_original_currency`. If
any of these differ, the rows are treated as different transactions, not
duplicates, and a warning on stderr names both rows.

The ID assumes that a row's transaction month is also its statement month. That
isn't always true: a bank can issue a correction on a later statement dated in
an earlier month (seen in a real run: an April-dated payment and reversal on the
May statement, numbered 1 and 2, clashing with April's own rows 1 and 2). The
same happens if a statement's numbering restarts within a month, or if rows are
added by hand. The clash check handles these safely, so the warning is
informational and nothing needs fixing. If it becomes too noisy, the options are
a statement identifier column in the standard format (the proper fix, but it
changes every converter) or renumbering the odd rows in the history file.

### Steps, in order (each step only sees rows still unfilled)

0. **Same transaction already in history.** If a duplicate (see above) has a
   category in history, use it (source `history_duplicate`).
1. **Exact history match** on (`Account`, `Transaction_description`). Use the
   most common category, and record how consistent it is (e.g. `14/14`).
2. **Payee history match** on (`Account`, direction, normalised payee), first
   with the memo (the last field of the description) when there is one, then
   without. The normalisation is generic (no bank-specific formats): strip noise
   prefixes, split into fields on `/`, `|` and `*`, drop words containing digits,
   take the first field of at least 4 characters. Direction (debit or credit) is
   part of the key.
   If steps 1 or 2 give `financial service` for a row that looks like a transfer,
   the row is not filled yet; it goes on to step 3.
3. **Transfer pairing**, only for rows still blank. Match a debit in one of our
   accounts with a credit in another of our accounts (one-to-one, over all
   input and history rows, so a new blank can't steal a partner that already
   has its true pair):
   - amounts equal in original currency, **or** equal in GBP within ~2% (for
     exchange-rate differences on international transfers) when both descriptions
     look like transfers;
   - dates within ~3 days. The credit often arrives *before* the UK card
     debit is posted, so the window must work in both directions.
   Then, by the partner's category:
   - `financial service`: fill the blank row with `financial service`
     (source `transfer_pair`);
   - also blank: fill both;
   - anything else: **leave the blank row blank**, with a note naming the
     partner and its category, and a check note on the partner and a warning on
     stderr, because the transfer probably won't net to zero.
   Rows that look like transfers but have no partner are not guessed; they get a
   note saying so.
4. Otherwise leave `Category` blank and add a note saying no match was found.
5. **Pairing check**, over all rows: when both sides of a pair are categorised
   and exactly one is `financial service`, a check note is added to the input
   row(s) and a warning goes to stderr.
6. **(Not now; maybe later) LLM suggestion** for anything still blank. Send the
   category list, the row, the OPay note, and the most similar past rows.
   This sends transaction details to an external API, so it must be opt-in
   (e.g. `--llm` flag) and off by default.

### Output
The output CSV is written to stdout, so it can be redirected to a file
(`> filled.csv`) or piped on. Any warnings or a summary go to stderr, so they
never end up in the CSV. The output has exactly the same columns as the input
(the standard format), so it can go straight on to the next step without any
extra columns.

- **Empty `Category`:** the script writes its suggestion directly into
  `Category`, and appends a caveat to `Comments` saying the category was
  machine-filled, how, and how confident it is, e.g.
  `[auto-category: exact 14/14]`, `[auto-category: payee 3/5]`,
  `[auto-category: transfer_pair with Lloyds 5/3/2026 row 12]`
  or `[auto-category: none]`.
- **Low confidence is still filled.** For now the best guess is always written,
  even when history is split (e.g. `payee 1/3`); the note shows the ratio so
  it can be checked. A minimum-confidence threshold could be added later.
- **Non-empty `Category`:** never changed. The only note it can get is the
  transfer-partner check above, e.g.
  `[auto-category check: transfer partner Lloyds 5/3/2026 row 12 but categorised food]`.
- **Never delete data.** No input value is removed or overwritten. Notes are
  only ever *appended* to `Comments`, after any existing text with a `; `
  separator. Every input row appears in the output, in the same order.
- **Notes mark a row as done.** A row whose `Comments` already contain
  `[auto-category` is never filled again and never gets a second note, so
  running the script twice changes nothing. This holds even if the user has
  since cleared its `Category`: the row stays blank. To have the script fill
  it again, the user deletes the note as well.

The user reviews the whole output in a spreadsheet, focusing on the rows whose
`Comments` contain `[auto-category` (especially low-confidence and `none` rows),
corrects wrong categories and keeps the notes. The reviewed file becomes history
for the next run, so suggestions improve over time.

### Normalisation
- Trim whitespace from history categories (e.g. `"food "` vs `"food"`).
- Possibly map known synonyms (e.g. `groceries` → `food`).
- The valid category list is the set of categories in history, plus the budget
  categories.

## Tests

Use end-to-end testthat tests, matching the existing scripts:
`tests/data/suggest_categories/{input,expected}/`.

**Fixtures must be synthetic.** This repo is public, so fixtures must contain
no real transactions, payee names or account numbers. The fixtures should
cover:
- a same-day transfer pair;
- a transfer pair where the credit arrives a day before the debit;
- a transfer pair that crosses a month boundary;
- an international transfer with an exchange-rate difference;
- a transfer with no partner, which must be flagged and not guessed;
- exact, payee and no-match history cases;
- an ambiguous payee (split history), which must give low confidence;
- an existing category, which must be preserved, with no note added;
- an existing comment, which must be kept, with the note appended after it;
- running the script on its own output, which must change nothing;
- a row with an `[auto-category:` note and a cleared `Category`, which must
  stay blank;
- a transfer pair where one side already has a category, both when it is and
  isn't `financial service`;
- duplicate rows within history, between input and history, and within the
  input, each with the right stderr warning;
- an uncategorised input row whose duplicate in history has a category;
- every input row and value appears unchanged in the output, apart from filled
  empty categories and appended comments.

## Decisions
- **R**, matching most of the existing scripts: `argparser` for arguments
  (`-` for stdin, as in `convert_single_bank_statement_to_new_format.R`),
  `readr`/`dplyr`/`stringr` for the work, and `testthat` for tests. Transfer
  pairing uses `dplyr` inequality joins (`join_by(between(...))`, dplyr ≥ 1.1).
- **Transfer pairing looks at the end of the history** as well as the input.
  History rows are only used for matching; they never appear in the output.
- **The LLM step is left out for now.** It isn't part of the first version.
