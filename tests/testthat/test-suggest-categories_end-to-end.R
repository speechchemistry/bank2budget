script <- "../../scripts/suggest_categories.R"
data_dir <- "../data/suggest_categories"
in_file <- function(name) file.path(data_dir, "input", name)
expected_file <- function(name) file.path(data_dir, "expected", name)

main_history <- c(in_file("history_main.csv"), in_file("history_second.csv"))
dup_history <- c(in_file("dup_a.csv"), in_file("dup_b.csv"))

run_script <- function(input, history = character(), stdin = NULL) {
  stderr_file <- tempfile()
  args <- c(script, input)
  if (length(history) > 0) args <- c(args, "--history", history)
  result <- system2("Rscript", args = args, stdout = TRUE, stderr = stderr_file,
                    stdin = if (is.null(stdin)) "" else stdin)
  list(stdout = result, stderr = readLines(stderr_file))
}

read_all_char <- function(lines) {
  readr::read_csv(I(paste(lines, collapse = "\n")),
                  col_types = readr::cols(.default = readr::col_character()),
                  na = character(), trim_ws = FALSE)
}

test_that("history lookups: exact, payee+memo, payee, none and untouched rows", {
  result <- run_script(in_file("input_history.csv"), main_history)
  expect_equal(result$stdout, readLines(expected_file("history.csv")))
  expect_true(any(grepl("duplicate row\\(s\\) within the history files", result$stderr)))
})

test_that("transfer pairing and pairing check", {
  result <- run_script(in_file("input_transfers.csv"), main_history)
  expect_equal(result$stdout, readLines(expected_file("transfers.csv")))
  expect_true(any(grepl("is categorised 'food'.*left blank", result$stderr)))
  expect_true(any(grepl("'financial service' / 'gifts'", result$stderr)))
})

test_that("duplicates and ID clashes", {
  result <- run_script(in_file("input_duplicates.csv"), dup_history)
  expect_equal(result$stdout, readLines(expected_file("duplicates.csv")))
  expect_true(any(grepl("duplicate row\\(s\\) within the history files", result$stderr)))
  expect_true(any(grepl("history row\\(s\\) also appear in the input", result$stderr)))
  expect_true(any(grepl("duplicate row\\(s\\) within the input", result$stderr)))
  expect_true(any(grepl("ID clash.*CLASH ONE.*CLASH TWO", result$stderr)))
})

test_that("running the script on its own output changes nothing", {
  cases <- list(
    list("history.csv", main_history),
    list("transfers.csv", main_history),
    list("duplicates.csv", dup_history)
  )
  for (case in cases) {
    result <- run_script(expected_file(case[[1]]), case[[2]])
    expect_equal(result$stdout, readLines(expected_file(case[[1]])))
  }
})

test_that("input can be read from stdin", {
  result <- run_script("-", main_history, stdin = in_file("input_history.csv"))
  expect_equal(result$stdout, readLines(expected_file("history.csv")))
})

test_that("no data is lost: only empty categories filled and comments appended", {
  cases <- list(
    list("input_history.csv", "history.csv"),
    list("input_transfers.csv", "transfers.csv"),
    list("input_duplicates.csv", "duplicates.csv")
  )
  for (case in cases) {
    before <- read_all_char(readLines(in_file(case[[1]])))
    after <- read_all_char(readLines(expected_file(case[[2]])))
    expect_equal(nrow(after), nrow(before))
    expect_equal(names(after), names(before))
    unchanged <- setdiff(names(before), c("Category", "Comments"))
    expect_equal(after[unchanged], before[unchanged])
    kept <- before$Category != ""
    expect_equal(after$Category[kept], before$Category[kept])
    expect_true(all(startsWith(after$Comments, before$Comments)))
  }
})

test_that("a missing required column gives a clear error", {
  bad <- tempfile(fileext = ".csv")
  writeLines(c("Day,Month", "1,1"), bad)
  result <- suppressWarnings(run_script(bad))
  expect_true(any(grepl("missing required column", result$stderr)))
  expect_true(any(grepl("Category", result$stderr)))
})
