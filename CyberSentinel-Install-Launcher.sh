#!/usr/bin/env bash
# ============================================================
#  CyberSentinel — Public Install Launcher
# ------------------------------------------------------------
#  Public repo : ansh-gadhia/CyberSentinel-Agent-Files
#  Private repo: Virtual-Galaxy-Infotech-Ltd/CyberSentinel-SIEM
#
#  Collects and validates a GitHub PAT, then pulls the private
#  installer into tmpfs (/dev/shm) and executes it. Nothing
#  touches persistent disk.
# ============================================================

set -o pipefail

# ------------------------------------------------------------
# Configuration — override via environment if needed
# ------------------------------------------------------------
PUBLIC_REPO="${CS_PUBLIC_REPO:-ansh-gadhia/CyberSentinel-Agent-Files}"
PUBLIC_REF="${CS_PUBLIC_REF:-main}"
LAUNCHER_PATH="${CS_LAUNCHER_PATH:-CyberSentinel-Install-Launcher.sh}"

PRIVATE_REPO="${CS_PRIVATE_REPO:-Virtual-Galaxy-Infotech-Ltd/CyberSentinel-SIEM}"
PRIVATE_REF="${CS_PRIVATE_REF:-main}"
PRIVATE_SCRIPT_PATH="${CS_PRIVATE_SCRIPT_PATH:-AGENTS/INSTALLATION-SCRIPTS/CyberSentinel-Linux-Install.sh}"

GITHUB_API="https://api.github.com"
GITHUB_API_VERSION="2022-11-28"
SELF_URL="https://raw.githubusercontent.com/${PUBLIC_REPO}/${PUBLIC_REF}/${LAUNCHER_PATH}"

MAX_ATTEMPTS=3
API_TIMEOUT=15
FETCH_TIMEOUT=60

# ============================================================
# TTY guard — re-exec with a real terminal if stdin is a pipe.
# (Handles the `curl ... | sudo bash` invocation style.)
# ============================================================
if [ ! -t 0 ]; then
    if [ ! -e /dev/tty ]; then
        echo "Error: no controlling terminal available. Download the script and run it directly." >&2
        exit 1
    fi

    SELF_TMP=$(mktemp /dev/shm/.cs_launcher_XXXXXX) || {
        echo "Error: could not create a temporary file in /dev/shm." >&2
        exit 1
    }
    chmod 700 "$SELF_TMP"

    if ! curl -fsSL --tlsv1.2 --max-time "$FETCH_TIMEOUT" "$SELF_URL" -o "$SELF_TMP"; then
        echo "Error: failed to fetch the launcher from ${PUBLIC_REPO}. Check your network connection." >&2
        rm -f "$SELF_TMP"
        exit 1
    fi

    if ! head -n 1 "$SELF_TMP" | grep -q '^#!'; then
        echo "Error: the downloaded launcher does not look like a shell script. Aborting." >&2
        rm -f "$SELF_TMP"
        exit 1
    fi

    bash "$SELF_TMP" < /dev/tty
    EXIT_CODE=$?
    rm -f "$SELF_TMP"
    exit $EXIT_CODE
fi

# ============================================================
# Colours and output helpers
# ============================================================
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

success() { echo -e "  ${GREEN}✔ ${1}${NC}"; }
warn()    { echo -e "  ${YELLOW}⚠ ${1}${NC}"; }
error()   { echo -e "  ${RED}✘ ${1}${NC}" >&2; }

# ============================================================
# Cleanup trap
# ============================================================
AUTH_CFG=""
INSTALLER_TMP=""

cleanup() {
    stty sane 2>/dev/null || true
    [ -n "$AUTH_CFG" ]      && rm -f "$AUTH_CFG"
    [ -n "$INSTALLER_TMP" ] && rm -f "$INSTALLER_TMP"
    unset CS_GITHUB_TOKEN CS_TOKEN_PREVALIDATED _RAW_TOKEN
    return 0
}
trap cleanup EXIT

# ============================================================
# Preconditions
# ============================================================
if [ "$EUID" -ne 0 ]; then
    echo -e "${RED}Please run as root (sudo).${NC}" >&2
    exit 1
fi

if ! command -v curl >/dev/null 2>&1; then
    echo -e "${RED}curl is required but not installed. Install it with: apt-get install -y curl${NC}" >&2
    exit 1
fi

# ============================================================
# Token input and validation
# ============================================================

# Masked input via bash's built-in `read -s`, explicitly bound to
# /dev/tty so it survives the re-exec above.
read_masked() {
    local __var="$1" __prompt="$2" __input=""
    printf "%s" "$__prompt" > /dev/tty
    IFS= read -rs __input < /dev/tty
    echo > /dev/tty
    printf -v "$__var" '%s' "$__input"
}

mask_token() {
    local token="$1" stars
    if [ ${#token} -gt 8 ]; then
        stars=$(printf '%*s' $(( ${#token} - 8 )) '' | tr ' ' '*')
        printf '%s%s%s' "${token:0:4}" "$stars" "${token: -4}"
    else
        printf '****'
    fi
}

# Returns: 0 = valid + repo access
#          1 = invalid or expired token
#          2 = valid token, no access to the repo
#          3 = network/API error
validate_github_token() {
    local token="$1" http_code

    [ -z "$token" ] && return 1

    http_code=$(curl -s -o /dev/null -w "%{http_code}" \
        --tlsv1.2 --max-time "$API_TIMEOUT" \
        -H "Authorization: Bearer $token" \
        -H "X-GitHub-Api-Version: $GITHUB_API_VERSION" \
        "${GITHUB_API}/user" 2>/dev/null)

    [[ "$http_code" =~ ^[0-9]+$ ]] || return 3
    [ "$http_code" -eq 200 ] || return 1

    http_code=$(curl -s -o /dev/null -w "%{http_code}" \
        --tlsv1.2 --max-time "$API_TIMEOUT" \
        -H "Authorization: Bearer $token" \
        -H "X-GitHub-Api-Version: $GITHUB_API_VERSION" \
        "${GITHUB_API}/repos/${PRIVATE_REPO}" 2>/dev/null)

    [[ "$http_code" =~ ^[0-9]+$ ]] || return 3

    case "$http_code" in
        200)      return 0 ;;
        403|404)  return 2 ;;
        *)        return 1 ;;
    esac
}

# ============================================================
# Banner
# ============================================================
echo -e "${CYAN}${BOLD}"
echo "  ██████╗██╗   ██╗██████╗ ███████╗██████╗"
echo " ██╔════╝╚██╗ ██╔╝██╔══██╗██╔════╝██╔══██╗"
echo " ██║      ╚████╔╝ ██████╔╝█████╗  ██████╔╝"
echo " ██║       ╚██╔╝  ██╔══██╗██╔══╝  ██╔══██╗"
echo " ╚██████╗   ██║   ██████╔╝███████╗██║  ██║"
echo "  ╚═════╝   ╚═╝   ╚═════╝ ╚══════╝╚═╝  ╚═╝"
echo "       S E N T I N E L   I N S T A L L E R"
echo -e "${NC}"
echo -e "\n${BOLD}${CYAN}══════════════════════════════════════════${NC}"
echo -e "  ${BOLD}Step 0 │ GitHub Token Validation${NC}"
echo -e "${CYAN}══════════════════════════════════════════${NC}"
echo -e "  Repository: ${BOLD}${PRIVATE_REPO}${NC} (${PRIVATE_REF})"
echo ""

attempt=0
_RAW_TOKEN=""

while [ $attempt -lt $MAX_ATTEMPTS ]; do
    attempt=$(( attempt + 1 ))

    read_masked _RAW_TOKEN "  Enter GitHub Personal Access Token: "

    if [ -z "$_RAW_TOKEN" ]; then
        error "No token entered (attempt $attempt/$MAX_ATTEMPTS)."
    else
        echo -e "  Token entered: ${YELLOW}$(mask_token "$_RAW_TOKEN")${NC}"
        printf "  Validating token...\n"

        validate_github_token "$_RAW_TOKEN"
        case $? in
            0)
                success "Token is valid and has access to the repository."
                break
                ;;
            2)
                error "Token is valid but cannot access '${PRIVATE_REPO}' (attempt $attempt/$MAX_ATTEMPTS)."
                warn  "Grant the token 'repo' scope (classic) or 'Contents: read' (fine-grained)."
                ;;
            3)
                error "Could not reach the GitHub API (attempt $attempt/$MAX_ATTEMPTS)."
                warn  "Check your network connection, DNS, and any outbound proxy."
                ;;
            *)
                error "Invalid or expired token (attempt $attempt/$MAX_ATTEMPTS)."
                ;;
        esac
    fi

    if [ $attempt -eq $MAX_ATTEMPTS ]; then
        error "Too many failed attempts. Exiting."
        exit 1
    fi
    echo -e "  ${YELLOW}Please try again.${NC}"
done

# ============================================================
# Fetch the private installer into tmpfs, then execute it.
#
# Note: raw.githubusercontent.com does not reliably honour
# Authorization headers for private repos. The API contents
# endpoint with `Accept: application/vnd.github.raw` is the
# supported way to pull a private file.
# ============================================================
AUTH_CFG=$(mktemp /dev/shm/.cs_curl_XXXXXX) || {
    error "Could not create a temporary file in /dev/shm."
    exit 1
}
chmod 600 "$AUTH_CFG"
printf 'header = "Authorization: Bearer %s"\n' "$_RAW_TOKEN" > "$AUTH_CFG"

INSTALLER_TMP=$(mktemp /dev/shm/.cs_install_XXXXXX) || {
    error "Could not create a temporary file in /dev/shm."
    exit 1
}
chmod 600 "$INSTALLER_TMP"

printf "  Fetching installer...\n"
if ! curl -fsSL --tlsv1.2 --max-time "$FETCH_TIMEOUT" \
        --config "$AUTH_CFG" \
        -H "Accept: application/vnd.github.raw" \
        -H "X-GitHub-Api-Version: $GITHUB_API_VERSION" \
        -o "$INSTALLER_TMP" \
        "${GITHUB_API}/repos/${PRIVATE_REPO}/contents/${PRIVATE_SCRIPT_PATH}?ref=${PRIVATE_REF}"; then
    error "Failed to download the installer from ${PRIVATE_REPO}."
    error "Verify the path exists on branch '${PRIVATE_REF}': ${PRIVATE_SCRIPT_PATH}"
    exit 1
fi

if [ ! -s "$INSTALLER_TMP" ] || ! head -n 1 "$INSTALLER_TMP" | grep -q '^#!'; then
    error "The downloaded installer is empty or malformed. Aborting."
    exit 1
fi

success "Installer retrieved."

# Hand the pre-validated token to the installer, then scrub our copy.
export CS_GITHUB_TOKEN="$_RAW_TOKEN"
export CS_TOKEN_PREVALIDATED="1"
export CS_PRIVATE_REPO="$PRIVATE_REPO"
export CS_PRIVATE_REF="$PRIVATE_REF"
unset _RAW_TOKEN

bash "$INSTALLER_TMP"
INSTALL_EXIT=$?

unset CS_GITHUB_TOKEN CS_TOKEN_PREVALIDATED
exit $INSTALL_EXIT
