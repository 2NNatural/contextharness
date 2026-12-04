# Section filter for `run-tests.sh --only <regex>`. Reads a test file on stdin, prints the prelude
# (everything before the first section header), every block marked @setup, and every block holding
# a pass/fail/skip call whose id (first word of the message) matches the ERE in $HARNESS_TEST_ONLY.
# Section headers:  "# ------- Tnn title"   "# Tnn title" / "# Tnn: ..." / "# Tnn/Tmm ..."   "# @setup ..."
function flush() { if (keep) printf "%s", buf; buf = ""; keep = 0 }
BEGIN { re = ENVIRON["HARNESS_TEST_ONLY"]; keep = 1; buf = "" }
/^# -+ / || /^# T[0-9]+[ :\/]/ || /^# @setup/ { flush(); keep = ($0 ~ /@setup/) }
{
  buf = buf $0 "\n"
  s = $0
  while (match(s, /(^|[^A-Za-z_])(pass|fail|skip) +"[^" ]+/)) {
    id = substr(s, RSTART, RLENGTH); sub(/^[^"]*"/, "", id)
    if (id ~ re) keep = 1
    s = substr(s, RSTART + RLENGTH)
  }
}
END { flush() }
