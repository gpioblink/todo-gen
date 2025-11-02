#!/usr/bin/env bash

set -euo pipefail

PROJECT_OWNER=${PROJECT_OWNER:-gpioblink}
PROJECT_NUMBER=${PROJECT_NUMBER:-6}
REPO_SLUG=${REPO_SLUG:-gpioblink/todo-private}
MILESTONE_LEAD_DAYS=${MILESTONE_LEAD_DAYS:-31}
MILESTONE_FORCE_UPDATE=${MILESTONE_FORCE_UPDATE:-0}
GRAPHQL_QUERY=$(cat <<'GRAPHQL'
query($login: String!, $number: Int!, $after: String) {
  user(login: $login) {
    projectV2(number: $number) {
      title
      items(first: 100, after: $after) {
        pageInfo {
          hasNextPage
          endCursor
        }
        nodes {
          content {
            ... on Issue {
              title
              url
              milestone {
                title
                dueOn
              }
            }
            ... on PullRequest {
              title
              url
            }
            ... on DraftIssue {
              title
            }
          }
          dueField: fieldValueByName(name: "期限") {
            __typename
            ... on ProjectV2ItemFieldDateValue {
              date
            }
            ... on ProjectV2ItemFieldIterationValue {
              title
              startDate
              duration
            }
            ... on ProjectV2ItemFieldSingleSelectValue {
              name
            }
            ... on ProjectV2ItemFieldTextValue {
              text
            }
            ... on ProjectV2ItemFieldNumberValue {
              number
            }
          }
          durationField: fieldValueByName(name: "duration") {
            __typename
            ... on ProjectV2ItemFieldNumberValue {
              number
            }
            ... on ProjectV2ItemFieldTextValue {
              text
            }
            ... on ProjectV2ItemFieldSingleSelectValue {
              name
            }
          }
          estimateField: fieldValueByName(name: "所要時間見積もり") {
            __typename
            ... on ProjectV2ItemFieldNumberValue {
              number
            }
            ... on ProjectV2ItemFieldTextValue {
              text
            }
            ... on ProjectV2ItemFieldSingleSelectValue {
              name
            }
          }
        }
      }
    }
  }
}
GRAPHQL
)

usage() {
  cat <<'EOF'
Usage: project-dashboard.sh [--skip-milestones]

Displays items from the configured GitHub project and optionally maintains weekly milestones.

Environment overrides:
  PROJECT_OWNER          User or organization that owns the project (default: gpioblink)
  PROJECT_NUMBER         Project number identifier (default: 6)
  REPO_SLUG              Repository slug for milestone management (default: gpioblink/todo-private)
  MILESTONE_LEAD_DAYS    Number of days ahead to pre-create Sunday milestones (default: 31)
  MILESTONE_FORCE_UPDATE Force milestone update even if today is not Saturday (default: 0)
EOF
}

require_commands() {
  local missing=0
  for cmd in gh jq column date; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      echo "error: required command '$cmd' not found in PATH" >&2
      missing=1
    fi
  done
  if [[ $missing -eq 1 ]]; then
    exit 1
  fi
}

should_update_milestones() {
  if [[ $MILESTONE_FORCE_UPDATE -eq 1 ]]; then
    return 0
  fi
  local weekday
  weekday=$(date +%u)
  [[ $weekday -eq 6 ]]  # Saturday (ISO-8601, Monday=1)
}

iso_utc() {
  local day=$1
  date -u -d "$day" +"%Y-%m-%dT00:00:00Z"
}

ensure_milestones() {
  if ! should_update_milestones; then
    return
  fi

  local existing_json
  existing_json=$(gh api "repos/$REPO_SLUG/milestones?state=all&per_page=100" --paginate)

  prune_old_milestones "$existing_json"
  create_upcoming_sundays "$existing_json"
}

prune_old_milestones() {
  local milestones_json=$1
  local cutoff_ts
  cutoff_ts=$(date -d "today - ${MILESTONE_LEAD_DAYS} days" +%s)

  echo "$milestones_json" | jq -c '.[] | select(.due_on != null)' | while read -r milestone; do
    local due_on number due_ts
    due_on=$(jq -r '.due_on' <<<"$milestone")
    number=$(jq -r '.number' <<<"$milestone")
    due_ts=$(date -d "$due_on" +%s 2>/dev/null || echo 0)

    if [[ $due_ts -gt 0 && $due_ts -lt $cutoff_ts ]]; then
      gh api -X DELETE "repos/$REPO_SLUG/milestones/$number" >/dev/null
      echo "Deleted milestone #$number (due $due_on) for being older than cutoff." >&2
    fi
  done
}

milestone_exists() {
  local milestones_json=$1
  local title=$2
  echo "$milestones_json" | jq -e --arg title "$title" '.[] | select(.title == $title)' >/dev/null
}

create_upcoming_sundays() {
  local milestones_json=$1
  local start_date next_sunday target_date target_ts today_ts

  today_ts=$(date +%s)
  next_sunday=$(date -d 'next sunday' +%Y-%m-%d)
  target_date=$next_sunday

  while :; do
    target_ts=$(date -d "$target_date" +%s)
    if (( target_ts - today_ts > MILESTONE_LEAD_DAYS * 24 * 3600 )); then
      break
    fi
    if ! milestone_exists "$milestones_json" "$target_date"; then
      gh api -X POST "repos/$REPO_SLUG/milestones" \
        -f title="$target_date" \
        -f due_on="$(iso_utc "$target_date")" >/dev/null
      echo "Created milestone '$target_date' due on $target_date." >&2
      milestones_json=$(gh api "repos/$REPO_SLUG/milestones?state=all&per_page=100")
    fi
    target_date=$(date -d "$target_date + 7 days" +%Y-%m-%d)
  done
}

fetch_project_items() {
  local cursor=""
  local items_json='[]'

  while :; do
    local response
    if ! response=$(gh api graphql \
      -F login="$PROJECT_OWNER" \
      -F number="$PROJECT_NUMBER" \
      -F after="$cursor" \
      -f query="$GRAPHQL_QUERY" 2>/tmp/gh_project_error.log); then
      cat /tmp/gh_project_error.log >&2
      rm -f /tmp/gh_project_error.log
      return 1
    fi
    if [[ -s /tmp/gh_project_error.log ]]; then
      cat /tmp/gh_project_error.log >&2
      rm -f /tmp/gh_project_error.log
    fi

    if jq -e '.errors? // [] | length > 0' >/dev/null 2>&1 <<<"$response"; then
      jq -r '.errors[]?.message' <<<"$response" >&2
      echo "Hint: grant your GitHub token the 'read:project' scope, e.g. 'gh auth refresh -h read:project'." >&2
      return 1
    fi

    local nodes
    nodes=$(jq '.data.user.projectV2.items.nodes' <<<"$response")
    items_json=$(jq -s '.[0] + .[1]' <(printf '%s' "$items_json") <(printf '%s' "$nodes"))

    local has_next
    has_next=$(jq -r '.data.user.projectV2.items.pageInfo.hasNextPage' <<<"$response")
    if [[ $has_next != "true" ]]; then
      break
    fi
    cursor=$(jq -r '.data.user.projectV2.items.pageInfo.endCursor // ""' <<<"$response")
    if [[ -z $cursor || $cursor == "null" ]]; then
      break
    fi
  done

  printf '%s\n' "$items_json"
}

field_to_string_jq='
def field_to_text:
  if . == null then ""
  elif .__typename == "ProjectV2ItemFieldDateValue" then .date
  elif .__typename == "ProjectV2ItemFieldIterationValue" then
    (.startDate // "") + (if .duration != null then " (+" + (.duration | tostring) + "d)" else "" end)
  elif .__typename == "ProjectV2ItemFieldSingleSelectValue" then .name
  elif .__typename == "ProjectV2ItemFieldTextValue" then .text
  elif .__typename == "ProjectV2ItemFieldNumberValue" then (.number | tostring)
  else ""
  end;
def normalize_date:
  if . == "" then ""
  elif (.|tostring) | contains("T") then (.|tostring | split("T")[0])
  else (.|tostring)
  end;
def choose_due:
  if (.content | type) == "object" and (.content.milestone? // null) != null and (.content.milestone.dueOn? // "") != "" then
    .content.milestone.dueOn
  elif .dueField != null then
    (.dueField | field_to_text)
  else
    ""
  end;
def choose_estimate:
  if .durationField != null then
    (.durationField | field_to_text)
  elif .estimateField != null then
    (.estimateField | field_to_text)
  else
    ""
  end;
def to_epoch:
  if . == "" or . == null then null
  else (try ((.|strptime("%Y-%m-%d")) | mktime) catch null)
  end;
map({
  "title": (.content.title // "-"),
  "due": (.|choose_due | normalize_date),
  "estimate": (.|choose_estimate),
  "due_epoch": (.|choose_due | normalize_date | to_epoch)
})
'

render_table() {
  local items_json=$1
  local rows_json
  rows_json=$(jq -c "$field_to_string_jq | sort_by(.due_epoch // 9999999999)[]" <<<"$items_json")

  if [[ -z ${rows_json//[[:space:]]/} ]]; then
    echo "No items found for project $PROJECT_NUMBER owned by $PROJECT_OWNER."
    return
  fi
  
  local today_epoch today_str tomorrow_epoch
  today_epoch=$(date -d "today 00:00" +%s)
  tomorrow_epoch=$(date -d "tomorrow 00:00" +%s)
  today_str=$(date +%Y-%m-%d)

  local rows=()
  local statuses=()

  while IFS= read -r row; do
    [[ -z ${row//[[:space:]]/} ]] && continue
    local title due estimate due_epoch status emoji
    title=$(jq -r '.title' <<<"$row")
    due=$(jq -r '.due // ""' <<<"$row")
    estimate=$(jq -r '.estimate // ""' <<<"$row")
    due_epoch=$(jq -r '.due_epoch' <<<"$row")
    if [[ $due_epoch != "null" ]]; then
      due_epoch=${due_epoch%.*}
    fi
    if [[ $due_epoch == "null" || -z $due_epoch ]]; then
      status="nodue"
      emoji="🌀"
    else
      if (( due_epoch < today_epoch )); then
        status="overdue"
        emoji="⚠️"
      elif (( due_epoch < tomorrow_epoch )); then
        status="today"
        emoji="🌿"
      else
        status="future"
        emoji="🗓️"
      fi
    fi
    rows+=("$emoji $title"$'\t'"$due"$'\t'"$estimate")
    statuses+=("$status")
  done <<<"$rows_json"

  local table_input=$'Title\tDue\tEstimate\n'
  for row in "${rows[@]}"; do
    table_input+=$row$'\n'
  done

  local table
  table=$(printf '%s' "$table_input" | column -ts $'\t')
  local header body
  header=$(printf '%s\n' "$table" | head -n1)
  body=$(printf '%s\n' "$table" | tail -n +2)

  printf '\033[1;36m%s\033[0m\n' "$header"
  if [[ -n ${body//[[:space:]]/} ]]; then
    local color_reset=$'\033[0m'
    local color_red=$'\033[1;31m'
    local color_green=$'\033[1;32m'
    local color_gray=$'\033[0;37m'
    local color_white=$'\033[1;37m'
    local color_blue=$'\033[1;34m'
    mapfile -t body_lines <<<"$body"
    for idx in "${!body_lines[@]}"; do
      local line=${body_lines[$idx]}
      local status=${statuses[$idx]}
      local color=$color_white
      case "$status" in
        overdue) color=$color_red ;;
        today) color=$color_green ;;
        future) color=$color_white ;;
        nodue) color=$color_gray ;;
      esac
      printf '%s%s%s\n' "$color" "$line" "$color_reset"
    done
  fi
}

main() {
  local skip_milestones=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --skip-milestones)
        skip_milestones=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        echo "Unknown argument: $1" >&2
        usage >&2
        exit 1
        ;;
    esac
  done

  require_commands

  if [[ $skip_milestones -eq 0 ]]; then
    ensure_milestones
  fi

  local items_json
  items_json=$(fetch_project_items)
  render_table "$items_json"
}

main "$@"
