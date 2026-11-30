test_that("firstbank_qif_to_standard_csv end-to-end", {
  script <- "../../scripts/firstbank_qif_to_standard_csv.py"

  # Prefer uv, which installs the dependencies declared in the script header.
  # Otherwise fall back to a Python that already has quiffen and pandas.
  uv_cmd <- Sys.which("uv")
  if (uv_cmd != "") {
    cmd <- uv_cmd
    cmd_args <- c("run", "--quiet", script)
  } else {
    cmd <- Sys.getenv("BANK2BUDGET_PYTHON", unset = Sys.which("python3"))
    skip_if(cmd == "", "neither uv nor python3 found")
    cmd_args <- script
  }

  dep_check <- suppressWarnings(system2(
    cmd,
    c(cmd_args, "--help"),
    stdout = TRUE,
    stderr = TRUE
  ))
  dep_status <- attr(dep_check, "status")
  skip_if(
    !is.null(dep_status) && dep_status != 0,
    paste(
      "Could not run script (need uv, or python3 with quiffen and pandas):",
      paste(dep_check, collapse = "\n")
    )
  )

  input <- "../data/firstbank_qif_to_standard_csv/input/firstbank_statement.qif"
  expected <- readLines(
    "../data/firstbank_qif_to_standard_csv/expected/firstbank_new_standard.csv"
  )

  result <- system2(
    cmd,
    args = c(cmd_args, "--exchange_rate_for_one_GBP", "1840", input),
    stdout = TRUE
  )

  expect_equal(result, expected)
})
