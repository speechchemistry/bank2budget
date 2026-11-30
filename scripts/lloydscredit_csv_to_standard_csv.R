#!/usr/bin/env Rscript

library(readr)
suppressMessages(library(dplyr))
suppressMessages(library(lubridate))
library(argparser)

p <- arg_parser("This script takes a Lloyds credit card CSV statement and
produces a standard CSV file so it can be combined with other banks and
further processed. Purchases are positive and payments/refunds are negative
in the Lloyds export, which already matches the debit-positive convention.")
p <- add_argument(p, "lloydscredit_csv_statement",
                  help = "the original Lloyds credit card CSV file")
p <- add_argument(
  p,
  "--exchange_rate_for_one_GBP",
  help = "exchange rate i.e. equivalent amount to one British pound",
  default = 1
)
argv <- parse_args(p)

# read everything as text so amounts and descriptions are not altered
raw <- read_csv(argv$lloydscredit_csv_statement,
                col_types = cols(.default = col_character()))

required_cols <- c("Transaction Date", "Transaction Type",
                   "Transaction Description", "Transaction Amount")
missing_cols <- setdiff(required_cols, names(raw))
if (length(missing_cols) > 0) {
  stop("Missing expected column(s): ", paste(missing_cols, collapse = ", "))
}

transactions <- raw |>
  filter(!is.na(`Transaction Date`)) |>
  mutate(
    date = dmy(`Transaction Date`),
    Day = day(date),
    Month = month(date),
    Year = year(date),
    Account = "Lloyds_credit_card",
    Transaction_type = `Transaction Type`,
    Transaction_description = `Transaction Description`,
    Category = NA_character_,
    Debit_positive_amount_in_original_currency = parse_number(`Transaction Amount`),
    Exchange_rate_for_one_GBP = as.numeric(argv$exchange_rate_for_one_GBP),
    Debit_positive_amount_in_GBP = round(
      Debit_positive_amount_in_original_currency / Exchange_rate_for_one_GBP,
      2
    ),
    Comments = NA_character_,
    Original_statement_row_number = row_number()
  )

if (any(is.na(transactions$date))) {
  stop("Could not parse some Transaction Date values (expected DD/MM/YYYY).")
}
if (any(is.na(transactions$Debit_positive_amount_in_original_currency))) {
  stop("Could not parse some Transaction Amount values.")
}

# format amounts as text to avoid floating-point artefacts such as
# 0.9500000000000001 in the CSV output
transactions <- transactions |>
  mutate(
    Debit_positive_amount_in_GBP = as.character(Debit_positive_amount_in_GBP),
    Debit_positive_amount_in_original_currency =
      as.character(Debit_positive_amount_in_original_currency)
  ) |>
  select(
    Day,
    Month,
    Year,
    Account,
    Transaction_type,
    Transaction_description,
    Category,
    Debit_positive_amount_in_GBP,
    Comments,
    Original_statement_row_number,
    Debit_positive_amount_in_original_currency,
    Exchange_rate_for_one_GBP
  )

cat(format_csv(transactions, na = ""))
