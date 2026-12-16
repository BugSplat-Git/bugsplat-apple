exec > "/tmp/Xcode_run_script.log" 2>&1

# Use osascript(1) to present notification banners; otherwise
osascript -e 'display notification "preparing and uploading symbols…" with title "BugSplat"'

# Downloads the BugSplat CLI (https://github.com/BugSplat-Git/bugsplat-cli) once, next to the project.
BUGSPLAT_CLI_VERSION="v0.5.0"
BUGSPLAT_CLI_DIR="$PROJECT_DIR/../../Tools/bugsplat-cli/$BUGSPLAT_CLI_VERSION"
BUGSPLAT_CLI_TARGET="$(uname -m | sed 's/arm64/aarch64/')-apple-darwin"
if [ ! -x "$BUGSPLAT_CLI_DIR/bugsplat" ]; then
    mkdir -p "$BUGSPLAT_CLI_DIR"
    curl -sSfL "https://github.com/BugSplat-Git/bugsplat-cli/releases/download/$BUGSPLAT_CLI_VERSION/bugsplat-cli-$BUGSPLAT_CLI_TARGET.tar.gz" | tar xz -C "$BUGSPLAT_CLI_DIR" --strip-components 1 "bugsplat-cli-$BUGSPLAT_CLI_TARGET/bugsplat"
fi

# Without client credentials or a `bugsplat login` session, skip the upload so the build still succeeds.
# whoami exits 3 when nobody is signed in; any other failure (a network error, say) fails the build.
if [ -z "$BUGSPLAT_CLIENT_ID" ] || [ -z "$BUGSPLAT_CLIENT_SECRET" ]; then
    BUGSPLAT_WHOAMI_ERRORS="$("$BUGSPLAT_CLI_DIR/bugsplat" whoami 2>&1 > /dev/null)"
    BUGSPLAT_WHOAMI_STATUS=$?
    if [ $BUGSPLAT_WHOAMI_STATUS -eq 3 ]; then
        echo "warning: BugSplat: set BUGSPLAT_CLIENT_ID and BUGSPLAT_CLIENT_SECRET, or run bugsplat login, to upload dSYMs. Skipping the upload."
        exit 0
    elif [ $BUGSPLAT_WHOAMI_STATUS -ne 0 ]; then
        echo "$BUGSPLAT_WHOAMI_ERRORS"
        exit $BUGSPLAT_WHOAMI_STATUS
    fi
fi

# Credentials: set BUGSPLAT_CLIENT_ID and BUGSPLAT_CLIENT_SECRET (OAuth client credentials
# from the database's Integrations page), or run `bugsplat login` once on this Mac.
# change this line to set the parameters of -b, -a and -v
"$BUGSPLAT_CLI_DIR/bugsplat" symbols upload -b "Fred" -a "App Name" -v "1.0 (1)" -d "$BUILT_PRODUCTS_DIR" -f "**/*.dSYM"
