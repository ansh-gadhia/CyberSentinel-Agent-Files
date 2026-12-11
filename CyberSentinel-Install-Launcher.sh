#!/usr/bin/env bash
# ============================================================
#  CyberSentinel — Public Install Launcher (Forgejo edition)
# ------------------------------------------------------------
#  Public repo : ansh-gadhia/CyberSentinel-Agent-Files (GitHub)
#  Private repo: Virtual-Galaxy-Infotech-Ltd/CyberSentinel-SIEM
#                on the internal Forgejo server (git.vgipl.com)
#
#  Collects and validates a Forgejo access token, then pulls the
#  private installer into tmpfs (/dev/shm) and executes it.
#  Nothing touches persistent disk, and the token is never
#  passed on a command line (it lives in a tmpfs curl config).
# ============================================================

set -o pipefail

# ------------------------------------------------------------
# Configuration — override via environment if needed
# ------------------------------------------------------------
PUBLIC_REPO="${CS_PUBLIC_REPO:-ansh-gadhia/CyberSentinel-Agent-Files}"
PUBLIC_REF="${CS_PUBLIC_REF:-main}"
LAUNCHER_PATH="${CS_LAUNCHER_PATH:-CyberSentinel-Install-Launcher.sh}"
SELF_URL="https://raw.githubusercontent.com/${PUBLIC_REPO}/${PUBLIC_REF}/${LAUNCHER_PATH}"

FORGEJO_URL="${CS_FORGEJO_URL:-https://git.vgipl.com}"
FORGEJO_API="${FORGEJO_URL%/}/api/v1"
# Optional: PEM bundle for an internal CA, if git.vgipl.com's TLS
# certificate is not signed by a publicly trusted CA.
FORGEJO_CA="${CS_FORGEJO_CA:-}"

PRIVATE_REPO="${CS_PRIVATE_REPO:-Virtual-Galaxy-Infotech-Ltd/CyberSentinel-SIEM}"
PRIVATE_REF="${CS_PRIVATE_REF:-main}"
PRIVATE_SCRIPT_PATH="${CS_PRIVATE_SCRIPT_PATH:-AGENTS/INSTALLATION-SCRIPTS/CyberSentinel-Linux-Install.sh}"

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
    unset CS_FORGEJO_TOKEN CS_TOKEN_PREVALIDATED _RAW_TOKEN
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

if [ -n "$FORGEJO_CA" ] && [ ! -r "$FORGEJO_CA" ]; then
    echo -e "${RED}CS_FORGEJO_CA is set but '${FORGEJO_CA}' is not readable.${NC}" >&2
    exit 1
fi

# Park the token in a tmpfs curl config: never on disk, never in argv.
AUTH_CFG=$(mktemp /dev/shm/.cs_curl_XXXXXX) || {
    echo -e "${RED}Could not create a temporary file in /dev/shm.${NC}" >&2
    exit 1
}
chmod 600 "$AUTH_CFG"

write_auth_cfg() {
    printf 'header = "Authorization: token %s"\n' "$1" > "$AUTH_CFG"
    [ -n "$FORGEJO_CA" ] && printf 'cacert = "%s"\n' "$FORGEJO_CA" >> "$AUTH_CFG"
    return 0
}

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

# Validates the token currently written to $AUTH_CFG by reading the
# private repo's metadata (needs only the 'repository: Read' scope).
# Returns: 0 = valid + repo access
#          1 = invalid, revoked or expired token          (HTTP 401)
#          2 = valid token, user cannot see the repo      (HTTP 404)
#          3 = network / TLS / server error
#          4 = token lacks the 'repository: Read' scope   (HTTP 403)
validate_forgejo_token() {
    local http_code
    http_code=$(curl -s -o /dev/null -w "%{http_code}" \
        --tlsv1.2 --max-time "$API_TIMEOUT" \
        --config "$AUTH_CFG" \
        -H "Accept: application/json" \
        "${FORGEJO_API}/repos/${PRIVATE_REPO}" 2>/dev/null)

    case "$http_code" in
        200) return 0 ;;
        401) return 1 ;;
        403) return 4 ;;
        404) return 2 ;;
        *)   return 3 ;;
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
echo -e "  ${BOLD}Step 0 │ Forgejo Token Validation${NC}"
echo -e "${CYAN}══════════════════════════════════════════${NC}"
echo -e "  Server    : ${BOLD}${FORGEJO_URL}${NC}"
echo -e "  Repository: ${BOLD}${PRIVATE_REPO}${NC} (${PRIVATE_REF})"
echo ""

attempt=0
_RAW_TOKEN=""

while [ $attempt -lt $MAX_ATTEMPTS ]; do
    attempt=$(( attempt + 1 ))

    read_masked _RAW_TOKEN "  Enter Forgejo Access Token: "

    if [ -z "$_RAW_TOKEN" ]; then
        error "No token entered (attempt $attempt/$MAX_ATTEMPTS)."
        warn  "Generate one at: ${FORGEJO_URL%/}/user/settings/applications"
    else
        echo -e "  Token entered: ${YELLOW}$(mask_token "$_RAW_TOKEN")${NC}"
        printf "  Validating token...\n"

        write_auth_cfg "$_RAW_TOKEN"
        validate_forgejo_token
        case $? in
            0)
                success "Token is valid and has access to the repository."
                break
                ;;
            2)
                error "Token is valid but its user cannot see '${PRIVATE_REPO}' (attempt $attempt/$MAX_ATTEMPTS)."
                warn  "Add the user to the org/team or as a collaborator on the repo."
                ;;
            3)
                error "Could not reach ${FORGEJO_URL} (attempt $attempt/$MAX_ATTEMPTS)."
                warn  "Check network / VPN / DNS for the Forgejo server."
                warn  "If it uses an internal CA, set CS_FORGEJO_CA=/path/to/ca.pem."
                ;;
            4)
                error "Token lacks the 'repository: Read' permission (attempt $attempt/$MAX_ATTEMPTS)."
                warn  "Create a token with repository → Read at ${FORGEJO_URL%/}/user/settings/applications"
                ;;
            *)
                error "Invalid, revoked or expired token (attempt $attempt/$MAX_ATTEMPTS)."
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
# Forgejo's /raw endpoint returns the file contents directly.
# ============================================================
INSTALLER_TMP=$(mktemp /dev/shm/.cs_install_XXXXXX) || {
    error "Could not create a temporary file in /dev/shm."
    exit 1
}
chmod 600 "$INSTALLER_TMP"

printf "  Fetching installer...\n"
if ! curl -fsSL --tlsv1.2 --max-time "$FETCH_TIMEOUT" \
        --config "$AUTH_CFG" \
        -o "$INSTALLER_TMP" \
        "${FORGEJO_API}/repos/${PRIVATE_REPO}/raw/${PRIVATE_SCRIPT_PATH}?ref=${PRIVATE_REF}"; then
    error "Failed to download the installer from ${PRIVATE_REPO}."
    error "Verify the path exists on branch '${PRIVATE_REF}': ${PRIVATE_SCRIPT_PATH}"
    exit 1
fi

if [ ! -s "$INSTALLER_TMP" ] || ! head -n 1 "$INSTALLER_TMP" | grep -q '^#!'; then
    error "The downloaded installer is empty or malformed. Aborting."
    exit 1
fi

success "Installer retrieved."

# The installer builds its own auth config — drop ours now.
rm -f "$AUTH_CFG"
AUTH_CFG=""

# Hand the pre-validated token to the installer, then scrub our copy.
export CS_FORGEJO_TOKEN="$_RAW_TOKEN"
export CS_TOKEN_PREVALIDATED="1"
export CS_FORGEJO_URL="$FORGEJO_URL"
export CS_FORGEJO_CA="$FORGEJO_CA"
export CS_PRIVATE_REPO="$PRIVATE_REPO"
export CS_PRIVATE_REF="$PRIVATE_REF"
unset _RAW_TOKEN

bash "$INSTALLER_TMP"
INSTALL_EXIT=$?

unset CS_FORGEJO_TOKEN CS_TOKEN_PREVALIDATED
exit $INSTALL_EXIT
