exec > "/tmp/Xcode_run_script.log" 2>&1

# Use osascript(1) to present notification banners; otherwise
osascript -e 'display notification "preparing and uploading symbols…" with title "BugSplat"'

# Downloads the BugSplat CLI (https://github.com/BugSplat-Git/bugsplat-cli) once, next to the project.
BUGSPLAT_CLI_VERSION="v0.4.0"
BUGSPLAT_CLI_DIR="$PROJECT_DIR/../../Tools/bugsplat-cli/$BUGSPLAT_CLI_VERSION"
BUGSPLAT_CLI_TARGET="$(uname -m | sed 's/arm64/aarch64/')-apple-darwin"
if [ ! -x "$BUGSPLAT_CLI_DIR/bugsplat" ]; then
    mkdir -p "$BUGSPLAT_CLI_DIR"
    curl -sSfL "https://github.com/BugSplat-Git/bugsplat-cli/releases/download/$BUGSPLAT_CLI_VERSION/bugsplat-cli-$BUGSPLAT_CLI_TARGET.tar.gz" | tar xz -C "$BUGSPLAT_CLI_DIR" --strip-components 1 "bugsplat-cli-$BUGSPLAT_CLI_TARGET/bugsplat"
fi

# Without client credentials or a `bugsplat login` session, skip the upload so the build still succeeds.
if { [ -z "$BUGSPLAT_CLIENT_ID" ] || [ -z "$BUGSPLAT_CLIENT_SECRET" ]; } && ! "$BUGSPLAT_CLI_DIR/bugsplat" whoami > /dev/null 2>&1; then
    echo "warning: BugSplat: set BUGSPLAT_CLIENT_ID and BUGSPLAT_CLIENT_SECRET, or run bugsplat login, to upload dSYMs. Skipping the upload."
    exit 0
fi

# Credentials: set BUGSPLAT_CLIENT_ID and BUGSPLAT_CLIENT_SECRET (OAuth client credentials
# from the database's Integrations page), or run `bugsplat login` once on this Mac.
# change this line to set the parameters of -b, -a and -v
"$BUGSPLAT_CLI_DIR/bugsplat" symbols upload -b "Fred" -a "App Name" -v "1.0 (1)" -d "$BUILT_PRODUCTS_DIR" -f "**/*.dSYM"
