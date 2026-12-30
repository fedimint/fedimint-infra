set -eu

repo=fedimint/fedimint

usage() {
  cat >&2 <<'EOF'
Usage: fedimint-github-requester check USERNAME contributor
EOF
  exit 64
}

fetch_contributor_logins() {
  output=$(
    gh api "repos/$repo/contributors" --paginate --slurp
  ) || return 2
  printf '%s' "$output" | jq -e '
    def valid_api_login:
      type == "string"
      and length >= 1
      and length <= 255
      and test("^[A-Za-z0-9-]+(\\[bot\\])?\\z");
    type == "array"
    and all(.[];
      type == "array"
      and all(.[];
        type == "object"
        and (.login | valid_api_login)))
  ' >/dev/null || return 2
  printf '%s' "$output" | jq -r '.[][].login'
}

check_contributor() {
  username=$1
  contributors=$(fetch_contributor_logins) || return
  printf '%s\n' "$contributors" |
    jq -eRs --arg username "$username" \
    '($username | ascii_downcase) as $wanted
     | split("\n")
     | map(select(length > 0) | ascii_downcase)
     | index($wanted) != null' >/dev/null
}

check_username() {
  username=$1
  case "$username" in
    "" | -* | *- | *--* | *[!A-Za-z0-9-]*)
      echo "invalid GitHub username" >&2
      exit 64
      ;;
  esac
  [ "${#username}" -le 39 ] || {
    echo "invalid GitHub username" >&2
    exit 64
  }
}

[ "$#" -eq 3 ] && [ "$1" = check ] && [ "$3" = contributor ] || usage
check_username "$2"
check_contributor "$2"
