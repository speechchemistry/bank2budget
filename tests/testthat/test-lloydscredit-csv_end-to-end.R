test_that("lloyds credit card CSV to standard CSV end-to-end", {
  input <- "../data/lloydscredit_csv_to_standard_csv/input/sample_lloydscredit_statement.csv"
  expected <- readLines(
    "../data/lloydscredit_csv_to_standard_csv/expected/lloydscredit_standard.csv"
  )

  result <- system2(
    "Rscript",
    args = c(
      "../../scripts/lloydscredit_csv_to_standard_csv.R",
      "--exchange_rate_for_one_GBP",
      "1",
      input
    ),
    stdout = TRUE
  )

  expect_equal(result, expected)
})
