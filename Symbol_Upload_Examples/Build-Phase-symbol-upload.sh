exec > "/tmp/Xcode_run_script.log" 2>&1

# Use osascript(1) to present notification banners; otherwise
osascript -e 'display notification "preparing and uploading symbols…" with title "BugSplat"'

# Build phases sign in with OAuth client credentials from the database's Integrations page.
# Set BUGSPLAT_CLIENT_ID and BUGSPLAT_CLIENT_SECRET in the environment Xcode runs in (for example a CI
# secret); don't commit them. Without them, skip the upload so the build still succeeds.
if [ -z "$BUGSPLAT_CLIENT_ID" ] || [ -z "$BUGSPLAT_CLIENT_SECRET" ]; then
    echo "warning: BugSplat: set BUGSPLAT_CLIENT_ID and BUGSPLAT_CLIENT_SECRET to upload dSYMs. Skipping the upload."
    exit 0
fi

# Downloads the BugSplat CLI (https://github.com/BugSplat-Git/bugsplat-cli) once, next to the project.
BUGSPLAT_CLI_VERSION="v0.5.0"
BUGSPLAT_CLI_DIR="$PROJECT_DIR/../../Tools/bugsplat-cli/$BUGSPLAT_CLI_VERSION"
BUGSPLAT_CLI_TARGET="$(uname -m | sed 's/arm64/aarch64/')-apple-darwin"
if [ ! -x "$BUGSPLAT_CLI_DIR/bugsplat" ]; then
    mkdir -p "$BUGSPLAT_CLI_DIR"
    curl -sSfL "https://github.com/BugSplat-Git/bugsplat-cli/releases/download/$BUGSPLAT_CLI_VERSION/bugsplat-cli-$BUGSPLAT_CLI_TARGET.tar.gz" | tar xz -C "$BUGSPLAT_CLI_DIR" --strip-components 1 "bugsplat-cli-$BUGSPLAT_CLI_TARGET/bugsplat"
fi

# change this line to set the parameters of -b, -a and -v. --dump-syms turns each dSYM into the Breakpad
# .sym file BugSplat 10.0's crash reports are symbolicated with and uploads that instead.
"$BUGSPLAT_CLI_DIR/bugsplat" symbols upload -b "Fred" -a "App Name" -v "1.0 (1)" -d "$BUILT_PRODUCTS_DIR" -f "**/*.dSYM" --dump-syms
