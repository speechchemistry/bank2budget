#!/usr/bin/env Rscript

# Fills empty `Category` values in a standard-format CSV from past (history)
# statements and by pairing up transfers between our own accounts.
# See docs/proposal_suggest_categories.md.
#
# Nothing is ever deleted: no input value is changed except an empty Category,
# and notes are only appended to Comments. Warnings and a summary go to stderr.

suppressMessages({
  library(readr)
  library(argparser)
  library(dplyr)
  library(stringr)
})

REQUIRED_COLUMNS <- c(
  "Day", "Month", "Year", "Account", "Transaction_description", "Category",
  "Comments", "Original_statement_row_number",
  "Debit_positive_amount_in_GBP", "Debit_positive_amount_in_original_currency"
)
NOTE_MARKER <- "[auto-category"
FINANCIAL_SERVICE <- "financial service"
DEFAULT_TRANSFER_PATTERN <- paste0(
  "(?i)transfer|^(REV:)?(FIP|UIP|CIP|IIP|ISW):|FBNMOBILE:|^FT TO|REMITLY|NAIRAGRAM"
)

warn <- function(...) message("Warning: ", ...)

# ---------------------------------------------------------------- payee / memo

# Splits a description into cleaned fields (see the proposal for the rules).
description_fields <- function(description) {
  d <- str_squish(str_to_upper(description))
  d <- str_remove(d, "^(TRANSFER TO|TRANSFER FROM|FT TO) ")
  fields <- str_split(d, "[/|*]")[[1]]
  fields <- vapply(fields, function(f) {
    f <- str_squish(f)
    # Leading `WORD:` prefixes, repeatedly
    while (str_detect(f, "^[^\\s:]+:")) f <- str_remove(f, "^[^\\s:]+:")
    # Leading `WORDS-` prefix made only of letters and spaces
    f <- str_remove(f, "^[A-Z ]+-")
    # Drop words containing a digit
    words <- str_split(f, " ")[[1]]
    str_squish(paste(words[!str_detect(words, "[0-9]")], collapse = " "))
  }, character(1), USE.NAMES = FALSE)
  fields
}

# Returns list(payee, memo) for one description.
payee_and_memo <- function(description) {
  fields <- description_fields(description)
  long <- which(nchar(fields) >= 4)
  if (length(long) == 0) return(list(payee = "", memo = ""))
  payee_index <- long[1]
  payee <- str_sub(fields[payee_index], 1, 12)
  last_index <- length(fields)
  memo <- if (last_index == 1 || last_index == payee_index || fields[last_index] == "") {
    ""
  } else {
    str_split(fields[last_index], " ")[[1]][1]
  }
  list(payee = payee, memo = memo)
}

# ---------------------------------------------------------------- reading

read_standard <- function(path, label) {
  data <- read_csv(
    path,
    col_types = cols(.default = col_character()),
    na = character(),
    trim_ws = FALSE,
    progress = FALSE
  )
  missing <- setdiff(REQUIRED_COLUMNS, names(data))
  if (length(missing) > 0) {
    stop("File '", label, "' is missing required column(s): ",
         paste(missing, collapse = ", "), call. = FALSE)
  }
  data
}

# Adds the helper columns (all start with a dot) used to match rows.
add_helpers <- function(data, source, transfer_pattern) {
  num <- function(x) suppressWarnings(as.numeric(x))
  descriptions <- unique(data$Transaction_description)
  parts <- lapply(descriptions, payee_and_memo)
  payee_lookup <- setNames(vapply(parts, `[[`, "", "payee"), descriptions)
  memo_lookup <- setNames(vapply(parts, `[[`, "", "memo"), descriptions)

  data |> mutate(
    .src = source,
    .seq = row_number(),
    .date = as.Date(sprintf(
      "%04d-%02d-%02d",
      suppressWarnings(as.integer(Year)),
      suppressWarnings(as.integer(Month)),
      suppressWarnings(as.integer(Day))
    ), optional = TRUE),
    .orig = num(Debit_positive_amount_in_original_currency),
    .gbp = num(Debit_positive_amount_in_GBP),
    .amt = coalesce(.gbp, .orig),
    .dir = case_when(is.na(.amt) ~ "unknown", .amt > 0 ~ "debit", .amt < 0 ~ "credit",
                     TRUE ~ "unknown"),
    .id = paste(Account, Month, Year, Original_statement_row_number, sep = "|"),
    .fk = paste(.id, Day, Transaction_description,
                Debit_positive_amount_in_original_currency, sep = "\r"),
    .cat = str_trim(Category),
    .payee = unname(payee_lookup[Transaction_description]),
    .memo = unname(memo_lookup[Transaction_description]),
    .transfer_like = str_detect(Transaction_description, transfer_pattern),
    .label = paste0(Account, " ", Day, "/", Month, "/", Year, " row ",
                    Original_statement_row_number)
  )
}

# ---------------------------------------------------------------- history lookups

# Most common category per key (ties alphabetical) with its n and m.
best_by_key <- function(history_table, keys) {
  history_table |>
    count(across(all_of(keys)), .cat, name = ".n") |>
    group_by(across(all_of(keys))) |>
    mutate(.m = sum(.n)) |>
    arrange(desc(.n), .cat, .by_group = TRUE, .locale = "C") |>
    slice(1) |>
    ungroup()
}

# One history step over the rows that are still open.
history_step <- function(work, history_table, keys, source, require_nonempty = character()) {
  eligible <- work$.fillable & is.na(work$.new_cat) & !work$.guarded
  for (column in require_nonempty) eligible <- eligible & work[[column]] != ""
  if (!any(eligible) || nrow(history_table) == 0) return(work)

  best <- best_by_key(history_table, keys)
  matched <- work |>
    mutate(.row = row_number()) |>
    filter(eligible) |>
    select(.row, all_of(keys)) |>
    inner_join(best, by = keys)
  if (nrow(matched) == 0) return(work)

  is_transfer <- work$.transfer_like[matched$.row]
  guarded <- str_to_lower(matched$.cat) == FINANCIAL_SERVICE & is_transfer
  work$.guarded[matched$.row[guarded]] <- TRUE
  fill <- matched[!guarded, ]
  work$.new_cat[fill$.row] <- fill$.cat
  work$.detail[fill$.row] <- paste0(source, " ", fill$.n, "/", fill$.m)
  work$.source[fill$.row] <- source
  work
}

# ---------------------------------------------------------------- transfer pairing

# One global one-to-one matching of debits with credits in different accounts.
# `universe` has columns .uid, Account, .date, .orig, .gbp, .amt, .transfer_like.
match_transfers <- function(universe, days, gbp_tolerance) {
  universe <- universe |> filter(!is.na(.date), !is.na(.amt), .amt != 0)
  debits <- universe |> filter(.amt > 0) |>
    transmute(d_uid = .uid, d_account = Account, d_date = .date, d_orig = .orig,
              d_gbp = .gbp, d_tl = .transfer_like)
  credits <- universe |> filter(.amt < 0) |>
    transmute(c_uid = .uid, c_account = Account, c_date = .date, c_orig = .orig,
              c_gbp = .gbp, c_tl = .transfer_like,
              c_lo = .date - days, c_hi = .date + days)
  empty <- tibble(d_uid = integer(), c_uid = integer())
  if (nrow(debits) == 0 || nrow(credits) == 0) return(empty)

  candidates <- inner_join(debits, credits, by = join_by(between(d_date, c_lo, c_hi))) |>
    filter(d_account != c_account) |>
    mutate(
      exact = !is.na(d_orig) & !is.na(c_orig) & abs(d_orig + c_orig) < 0.005,
      gbp_diff = abs(d_gbp + c_gbp),
      gbp_ok = !is.na(gbp_diff) & gbp_diff <= gbp_tolerance * abs(d_gbp) & d_tl & c_tl,
      date_diff = abs(as.numeric(d_date - c_date))
    ) |>
    filter(exact | gbp_ok) |>
    arrange(desc(exact), date_diff, gbp_diff, d_uid, c_uid)
  if (nrow(candidates) == 0) return(empty)

  used <- new.env(hash = TRUE)
  keep <- logical(nrow(candidates))
  for (i in seq_len(nrow(candidates))) {
    d <- as.character(candidates$d_uid[i])
    c <- as.character(candidates$c_uid[i])
    if (is.null(used[[d]]) && is.null(used[[c]])) {
      used[[d]] <- TRUE
      used[[c]] <- TRUE
      keep[i] <- TRUE
    }
  }
  candidates[keep, c("d_uid", "c_uid")]
}

# ---------------------------------------------------------------- main

p <- arg_parser(
  "Fill empty Category values in a standard-format CSV from history and transfer pairing"
)
p <- add_argument(p, "input", help = "standard-format CSV to fill in, or '-' for stdin")
p <- add_argument(p, "--history", nargs = Inf, default = NA_character_,
                  help = "past standard-format CSVs with categories filled in")
p <- add_argument(p, "--days", type = "integer", default = 3L,
                  help = "maximum days between the two sides of a transfer")
p <- add_argument(p, "--gbp_tolerance", type = "numeric", default = 0.02,
                  help = "relative GBP difference allowed for approximate transfer pairs")
p <- add_argument(p, "--transfer_pattern", default = DEFAULT_TRANSFER_PATTERN,
                  help = "regex for descriptions that look like transfers")
argv <- parse_args(p)

history_files <- as.character(argv$history)
history_files <- history_files[!is.na(history_files)]
transfer_pattern <- argv$transfer_pattern

input_path <- if (argv$input == "-") file("stdin") else argv$input
input_raw <- read_standard(input_path, if (argv$input == "-") "stdin" else argv$input)
output_columns <- names(input_raw)
input_label <- if (argv$input == "-") "input (stdin)" else basename(argv$input)

input <- add_helpers(input_raw, input_label, transfer_pattern)
history <- bind_rows(lapply(history_files, function(f) {
  add_helpers(read_standard(f, f), basename(f), transfer_pattern)
}))
if (nrow(history) == 0) {
  history <- add_helpers(input_raw[0, ], "history", transfer_pattern)
} else {
  history <- history |> mutate(.seq = row_number())
}

# --- ID clash check: same id but a different day, description or amount
all_rows <- bind_rows(input |> mutate(.where = "input"), history |> mutate(.where = "history"))
clashes <- all_rows |>
  group_by(.id) |>
  filter(n_distinct(.fk) > 1) |>
  group_by(.id, .fk) |>
  slice(1) |>
  group_by(.id) |>
  slice(1:2) |>
  summarise(text = paste0(
    "'", Transaction_description, "' (day ", Day, ", ", .src, ")", collapse = " and "
  ), .groups = "drop")
for (i in seq_len(nrow(clashes))) {
  warn("ID clash (e.g. a correction dated in an earlier month than its statement), treated as different transactions: ", clashes$.id[i], " is used by ",
       clashes$text[i])
}

# --- Duplicates within history (keep the first copy that has a category)
history <- history |>
  mutate(.has_cat = .cat != "") |>
  arrange(.fk, desc(.has_cat), .seq)
dup_history_keys <- unique(history$.fk[duplicated(history$.fk)])
if (length(dup_history_keys) > 0) {
  files <- unique(history$.src[history$.fk %in% dup_history_keys])
  warn(sum(duplicated(history$.fk)), " duplicate row(s) within the history files (",
       paste(files, collapse = ", "), "); each transaction counted once")
}
history <- history[!duplicated(history$.fk), ]

# --- Duplicates between input and history: history copy ignored
in_input <- history$.fk %in% input$.fk
if (any(in_input)) {
  warn(sum(in_input), " history row(s) also appear in the input (",
       paste(unique(history$.src[in_input]), collapse = ", "),
       "); the history copy is ignored for counting and pairing")
}
history_dup_category <- history[in_input & history$.has_cat, ] |>
  select(.fk, .dup_cat = .cat)
history <- history[!in_input, ]

# --- Duplicates within the input: all copies are output, only the first is used
input <- input |>
  mutate(
    .copy = duplicated(.fk),
    .fillable = Category == "" & !str_detect(Comments, fixed(NOTE_MARKER)),
    .has_note = str_detect(Comments, fixed(NOTE_MARKER)),
    .new_cat = NA_character_, .detail = NA_character_, .source = NA_character_,
    .guarded = FALSE, .check = NA_character_
  )
if (any(input$.copy)) {
  warn(sum(input$.copy), " duplicate row(s) within the input; all copies are kept ",
       "but each transaction is counted and paired once")
}

# --- History table: categorised history rows and categorised input rows
history_table <- bind_rows(
  history |> filter(.cat != "") |> select(Account, Transaction_description, .dir, .payee, .memo, .cat),
  input |> filter(.cat != "", !.copy) |> select(Account, Transaction_description, .dir, .payee, .memo, .cat)
)

work <- input

# --- Step 0: same transaction already in history
if (nrow(history_dup_category) > 0) {
  step0 <- work |> mutate(.row = row_number()) |>
    filter(.fillable) |>
    inner_join(history_dup_category, by = ".fk")
  work$.new_cat[step0$.row] <- step0$.dup_cat
  work$.detail[step0$.row] <- "history_duplicate"
  work$.source[step0$.row] <- "history_duplicate"
}

# --- Steps 1 and 2: history lookups
work <- history_step(work, history_table, c("Account", "Transaction_description"), "exact")
work <- history_step(work, history_table, c("Account", ".dir", ".payee", ".memo"),
                     "payee+memo", require_nonempty = c(".payee", ".memo"))
work <- history_step(work, history_table, c("Account", ".dir", ".payee"),
                     "payee", require_nonempty = ".payee")

# --- Step 3: transfer pairing over all rows (input except duplicate copies, plus history)
universe <- bind_rows(
  work |> filter(!.copy) |>
    mutate(.is_input = TRUE, .current = coalesce(.new_cat, .cat), .input_row = .seq),
  history |> filter(.cat != "") |>
    mutate(.is_input = FALSE, .current = .cat, .input_row = NA_integer_,
           .fillable = FALSE, .has_note = FALSE)
) |>
  mutate(.uid = row_number())

pairs <- match_transfers(universe, argv$days, argv$gbp_tolerance)
partner_of <- rep(NA_integer_, nrow(universe))
partner_of[pairs$d_uid] <- pairs$c_uid
partner_of[pairs$c_uid] <- pairs$d_uid

result_cat <- rep(NA_character_, nrow(universe))
result_detail <- rep(NA_character_, nrow(universe))
result_source <- rep(NA_character_, nrow(universe))
check_note <- rep(NA_character_, nrow(universe))

to_fill <- which(universe$.is_input & universe$.fillable & is.na(universe$.new_cat))
for (x in to_fill) {
  pr <- partner_of[x]
  if (is.na(pr)) next
  partner_cat <- universe$.current[pr]
  if (str_to_lower(partner_cat) == FINANCIAL_SERVICE || partner_cat == "") {
    result_cat[x] <- FINANCIAL_SERVICE
    result_detail[x] <- paste0("transfer_pair with ", universe$.label[pr])
    result_source[x] <- "transfer_pair"
  } else {
    result_detail[x] <- paste0("none, transfer partner ", universe$.label[pr],
                               " is categorised ", partner_cat)
    warn("transfer partner of ", universe$.label[x], " is categorised '", partner_cat,
         "' (", universe$.label[pr], "); left blank")
    if (universe$.is_input[pr] && !universe$.has_note[pr] && is.na(check_note[pr])) {
      check_note[pr] <- paste0(
        "transfer partner ", universe$.label[x], " but categorised ", partner_cat
      )
    }
  }
}

# --- Step 4: none
for (x in to_fill) {
  if (is.na(result_cat[x]) && is.na(result_detail[x])) {
    result_detail[x] <- if (universe$.guarded[x]) {
      "none, looks like a transfer but no partner found"
    } else {
      "none"
    }
  }
}

# --- Step 5: pairing check over all pairs involving an input row
final_cat <- coalesce(result_cat, universe$.current)
final_cat[is.na(final_cat)] <- ""
for (i in seq_len(nrow(pairs))) {
  a <- pairs$d_uid[i]
  b <- pairs$c_uid[i]
  if (!(universe$.is_input[a] || universe$.is_input[b])) next
  if (final_cat[a] == "" || final_cat[b] == "") next
  fin <- str_to_lower(final_cat[c(a, b)]) == FINANCIAL_SERVICE
  if (sum(fin) != 1) next
  warn("transfer pair ", universe$.label[a], " / ", universe$.label[b],
       " is categorised '", final_cat[a], "' / '", final_cat[b], "'")
  for (pair in list(c(a, b), c(b, a))) {
    x <- pair[1]
    other <- pair[2]
    if (universe$.is_input[x] && !universe$.has_note[x] && is.na(result_detail[x]) &&
        is.na(check_note[x]) && is.na(universe$.new_cat[x])) {
      check_note[x] <- paste0("transfer partner ", universe$.label[other],
                              " but categorised ", final_cat[x])
    }
  }
}

# --- Copy the pairing results back to the input rows
work$.new_cat[universe$.input_row[universe$.is_input]] <-
  coalesce(work$.new_cat[universe$.input_row[universe$.is_input]],
           result_cat[universe$.is_input])
step3 <- which(universe$.is_input & !is.na(result_detail))
work$.detail[universe$.input_row[step3]] <- result_detail[step3]
work$.source[universe$.input_row[step3]] <- result_source[step3]
checked <- which(universe$.is_input & !is.na(check_note))
work$.check[universe$.input_row[checked]] <- check_note[checked]

# --- Duplicate copies in the input inherit the result of the first copy
for (i in which(work$.copy & work$.fillable & is.na(work$.new_cat) & is.na(work$.detail))) {
  first <- which(!work$.copy & work$.fk == work$.fk[i])[1]
  if (!is.na(first) && !is.na(work$.detail[first])) {
    work$.new_cat[i] <- work$.new_cat[first]
    work$.detail[i] <- work$.detail[first]
    work$.source[i] <- work$.source[first]
  } else {
    work$.detail[i] <- "none"
  }
}
work$.detail <- ifelse(
  work$.copy & !is.na(work$.detail), paste0(work$.detail, ", duplicate in input"), work$.detail
)
# A duplicate copy that is categorised already is only mentioned in the warning.

# --- Build notes and output
note <- ifelse(
  !is.na(work$.detail), paste0("[auto-category: ", work$.detail, "]"),
  ifelse(!is.na(work$.check), paste0("[auto-category check: ", work$.check, "]"), NA_character_)
)
output <- input_raw
output$Category <- ifelse(is.na(work$.new_cat), output$Category, work$.new_cat)
output$Comments <- ifelse(
  is.na(note), output$Comments,
  ifelse(output$Comments == "", note, paste(output$Comments, note, sep = "; "))
)

stopifnot(nrow(output) == nrow(input_raw))
cat(format_csv(output, na = ""))

# --- Summary
filled <- table(work$.source[!is.na(work$.new_cat)])
blank_filled <- sum(!is.na(work$.new_cat))
left_blank <- sum(work$.fillable & is.na(work$.new_cat))
message(
  "suggest_categories: filled ", blank_filled, " row(s)",
  if (blank_filled > 0) paste0(" (", paste(names(filled), filled, collapse = ", "), ")") else "",
  "; left blank ", left_blank, " row(s)"
)
