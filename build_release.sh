#!/usr/bin/env bash
set -euo pipefail
mkdir -p build
rm -f build/*

export CGO_ENABLED=0
if [ $# -eq 0 ]; then
	# No version given: take the newest release heading of CHANGELOG.md (Keep a Changelog,
	# "## [vX.Y.Z] - date", "## [X.Y.Z]" or "## vX.Y.Z"). Refuse when the newest section is still
	# [Unreleased] or when its tag already exists, so a forgotten version bump does not rebuild an old release.
	if [ ! -f "CHANGELOG.md" ]; then
		echo "Error: version parameter is required (e.g., 1.0.0), no CHANGELOG.md to detect it from" >&2
		exit 1
	fi
	TOP_HEADING=$(grep -m1 -E '^## ' CHANGELOG.md || true)
	if echo "${TOP_HEADING}" | grep -qiE '^## \[?unreleased'; then
		echo "Error: the newest CHANGELOG.md section is [Unreleased]; rename it to the release version or pass the version (e.g., 1.0.0)" >&2
		exit 1
	fi
	DETECTED=$(echo "${TOP_HEADING}" | sed -nE 's/^## \[?v?([0-9]+\.[0-9]+\.[0-9]+[^] [:space:]]*)\]?.*/\1/p')
	if [ -z "${DETECTED}" ]; then
		echo "Error: no version found in the newest CHANGELOG.md heading '${TOP_HEADING}'; pass the version (e.g., 1.0.0)" >&2
		exit 1
	fi
	if git rev-parse -q --verify "refs/tags/v${DETECTED}" >/dev/null; then
		echo "Error: tag v${DETECTED} from CHANGELOG.md already exists; add a new CHANGELOG.md section, or pass v${DETECTED} explicitly to rebuild it" >&2
		exit 1
	fi
	echo "No version given, using v${DETECTED} from CHANGELOG.md"
	set -- "${DETECTED}"
fi

if [[ "$1" == v* ]]; then
	V="$1"
else
	V="v$1"
fi

# Project name (prefix of the asset names): the name of the git repository (last part of the origin URL, without .git),
# so a checkout reached through a symlink or kept in a differently named directory still gives the same asset names
# (the deployments download <repo>_<version>_linux-amd64). Without an origin: the real directory name (symlinks resolved).
PROJECTNAME=$(git remote get-url origin 2>/dev/null | sed -E 's#/+$##; s#\.git$##; s#.*[/:]##' || true)
if [ -z "${PROJECTNAME}" ]; then
	PROJECTNAME=$(basename "$(pwd -P)")
fi
UPX_COMPRESSION_LEVEL=5
# USE_UPX=false (in .build.cfg or the environment, or NO_UPX=1) skips the UPX compression,
# e.g. for services whose systemd unit sets MemoryDenyWriteExecute=yes: a UPX binary unpacks itself
# into writable and executable memory and is killed with SIGSEGV before it starts.
USE_UPX=${USE_UPX:-true}
BUILDTIME=$(date -u '+%Y-%m-%d_%H:%M:%S')
MAIN_PACKAGE=.
GOPARAMS="-s -w -X main.buildtime=$BUILDTIME -X main.buildversion=${V}"

# Read build configuration from .build.cfg if it exists
# Default to all platforms if no config file exists
BUILD_LINUX=true
BUILD_MACOS_AMD64=true
BUILD_MACOS_ARM64=true
BUILD_WINDOWS=true

if [ -f ".build.cfg" ]; then
	echo "Found .build.cfg, reading build configuration..."
	# Reset defaults to false when config file exists
	BUILD_LINUX=false
	BUILD_MACOS_AMD64=false
	BUILD_MACOS_ARM64=false
	BUILD_WINDOWS=false

	# Source the config file
	source .build.cfg
	echo "  USE_UPX: ${USE_UPX}"
	echo "  Pre-build command: ${PRE_BUILD_CMD:-none}"
	echo "  Main packages: ${MAIN_PACKAGES:-${MAIN_PACKAGE}}"

	echo "Build configuration:"
	echo "  Linux AMD64: $BUILD_LINUX"
	echo "  macOS AMD64: $BUILD_MACOS_AMD64"
	echo "  macOS ARM64: $BUILD_MACOS_ARM64"
	echo "  Windows AMD64: $BUILD_WINDOWS"
else
	echo "No .build.cfg found, building for all platforms"
fi

if [ -n "${NO_UPX:-}" ] && [ "${NO_UPX}" != "0" ]; then
	USE_UPX=false
fi
UPX=""
if [ "${USE_UPX}" = true ]; then
	UPX=$(command -v upx || true)
	echo "UPX compression: ${UPX:-upx not found, skipped}"
else
	echo "UPX compression: disabled (USE_UPX=false)"
fi

# Optional PRE_BUILD_CMD from .build.cfg: runs before the tests and the builds, e.g. code generation
# (templ, sqlc, CSS) whose output is not committed.
if [ -n "${PRE_BUILD_CMD:-}" ]; then
	echo "Running pre-build command: ${PRE_BUILD_CMD}"
	bash -c "${PRE_BUILD_CMD}"
fi

# Auto-detect main package when root has no Go files (cmd/<name>/ project layout)
if [ -z "${MAIN_PACKAGES:-}" ] && [ "$MAIN_PACKAGE" = "." ] && [ -z "$(ls *.go 2>/dev/null)" ]; then
	DETECTED=$(find . -maxdepth 4 -name "main.go" -not -path "*/vendor/*" | sort | head -1 | xargs dirname 2>/dev/null || true)
	if [ -n "$DETECTED" ]; then
		MAIN_PACKAGE="$DETECTED"
		echo "Auto-detected main package: $MAIN_PACKAGE"
	fi
fi

# What to build: TARGETS holds "<asset prefix>=<package>" pairs. Without MAIN_PACKAGES it is the one
# MAIN_PACKAGE under the project name, as before. MAIN_PACKAGES (space-separated) builds several binaries of
# one repository, e.g. "./cmd/foo-agent ./cmd/foo-server": each asset is named after the last element of its
# package path (foo-agent_<V>_linux-amd64), or after NAME in a "NAME=./cmd/path" entry.
TARGETS=()
if [ -n "${MAIN_PACKAGES:-}" ]; then
	if [ "$MAIN_PACKAGE" != "." ]; then
		echo "Error: set either MAIN_PACKAGE or MAIN_PACKAGES in .build.cfg, not both" >&2
		exit 1
	fi
	for ENTRY in ${MAIN_PACKAGES}; do
		if [[ "$ENTRY" == *=* ]]; then
			TARGET_NAME="${ENTRY%%=*}"
			TARGET_PKG="${ENTRY#*=}"
		else
			TARGET_PKG="$ENTRY"
			TARGET_NAME=$(basename "${TARGET_PKG%/}")
		fi
		if [ -z "$TARGET_NAME" ] || [ "$TARGET_NAME" = "." ] || [ -z "$TARGET_PKG" ]; then
			echo "Error: MAIN_PACKAGES entry '${ENTRY}' gives no binary name; use NAME=./path" >&2
			exit 1
		fi
		for T in ${TARGETS[@]+"${TARGETS[@]}"}; do
			if [ "${T%%=*}" = "$TARGET_NAME" ]; then
				echo "Error: two MAIN_PACKAGES entries build the binary name '${TARGET_NAME}'" >&2
				exit 1
			fi
		done
		TARGETS+=("${TARGET_NAME}=${TARGET_PKG}")
	done
	echo "Main packages: ${TARGETS[*]}"
else
	TARGETS+=("${PROJECTNAME}=${MAIN_PACKAGE}")
fi

echo "Starting tests..."
go test -v ./...

# build_target <name> <package> <GOOS> <GOARCH> <platform suffix> <compress: true|false>
build_target() {
	local OUT="build/${1}_${V}_${5}"
	env GOOS="$3" GOARCH="$4" go build -ldflags "${GOPARAMS}" -o "${OUT}" "$2"
	if [ "$6" = true ] && [ ${#UPX} -gt 0 ]; then
		${UPX} -${UPX_COMPRESSION_LEVEL} "${OUT}"
	fi
}

# build_all <label> <GOOS> <GOARCH> <platform suffix> <compress: true|false> builds every target for one platform.
build_all() {
	local T
	for T in "${TARGETS[@]}"; do
		echo "Building ${T%%=*} for $1..."
		build_target "${T%%=*}" "${T#*=}" "$2" "$3" "$4" "$5"
	done
}

if [ "$BUILD_LINUX" = true ]; then
	build_all "Linux AMD64" linux amd64 linux-amd64 true
fi
if [ "$BUILD_MACOS_AMD64" = true ]; then
	build_all "macOS AMD64" darwin amd64 macos-amd64 false
fi
if [ "$BUILD_MACOS_ARM64" = true ]; then
	build_all "macOS ARM64" darwin arm64 macos-arm64 false
fi
if [ "$BUILD_WINDOWS" = true ]; then
	build_all "Windows AMD64" windows amd64 windows-amd64.exe true
fi

# Function definitions

# release_body sets RELEASE_BODY to the CHANGELOG.md section for ${V}, or to
# "Release ${V}" if there is none. Matches "## [1.0.0]", "## v1.0.0 (date)",
# "## 1.0.0" etc. (same headings as update_release_descriptions.sh).
release_body() {
	RELEASE_BODY="Release ${V}"
	if [ ! -f "CHANGELOG.md" ]; then
		return
	fi
	echo "Found CHANGELOG.md, extracting release notes for ${V}..."
	local VERSION_NO_V="${V#v}"
	local CHANGELOG_SECTION
	CHANGELOG_SECTION=$(awk -v tag="${V}" -v ver="${VERSION_NO_V}" '
		$0 ~ "^## (\\[" tag "\\]|" tag "([[:space:](]|$))" \
		|| $0 ~ "^## (\\[" ver  "\\]|" ver  "([[:space:](]|$))" { found=1; next }
		found && /^## / { exit }
		found { print }
	' CHANGELOG.md | sed '/^[[:space:]]*$/{ N; /^\n[[:space:]]*$/d }' | sed '/[^[:space:]]/,$!d')
	if [ -n "$CHANGELOG_SECTION" ]; then
		echo "Extracted changelog section for ${V}"
		RELEASE_BODY="$CHANGELOG_SECTION"
	else
		echo "No changelog section found for ${V} or ${VERSION_NO_V}, using default body"
	fi
}

print_checksums() {
	echo ""
	echo "SHA256 checksums of built binaries:"
	echo "===================================="
	for FILE in build/*; do
		if [ -f "$FILE" ]; then
			sha256sum "$FILE"
		fi
	done
	echo ""
}

create_github_release() {
	if gh auth status >/dev/null 2>&1; then
		echo "GitHub CLI is authenticated."
	else
		echo "Error: GitHub CLI is not authenticated. Please run 'gh auth login'." >&2
		exit 1
	fi
	release_body
	echo "creating github release ${V}"
	# only attach what was built: libraries without binaries (all BUILD_* false in .build.cfg) have no assets,
	# and gh fails with "no matches found" for an asset glob that matches nothing
	local ASSETS=()
	local ASSET
	# every file in build/: with MAIN_PACKAGES the assets are named after the binaries, not the project
	for ASSET in ./build/*_"${V}"_*; do
		if [ -f "$ASSET" ]; then
			ASSETS+=("$ASSET")
		fi
	done
	if [ ${#ASSETS[@]} -eq 0 ]; then
		echo "No built binaries found in build/, creating the release without assets"
	fi
	gh release create --fail-on-no-commits --verify-tag --repo "${GIT_REPO_OWNER}/${GIT_REPO_NAME}" --title "${V}" --notes "${RELEASE_BODY}" "${V}" ${ASSETS[@]+"${ASSETS[@]}"}
}

create_gitea_release() {
	# create and upload to gitea
	if [ -f ~/.gitea_env ]; then
		echo "Creating release on Gitea..."
		source ~/.gitea_env

		# Get the commit SHA for the tag
		TAG_COMMIT=$(git rev-parse "${V}")
		echo "Tag ${V} points to commit: ${TAG_COMMIT}"

		release_body

		# Check if release already exists
		EXISTING_RELEASE=$(curl -s -H "Authorization: token ${GIT_TOKEN}" \
			"${GIT_URL}/api/v1/repos/${GIT_REPO_OWNER}/${GIT_REPO_NAME}/releases/tags/${V}")

		if echo "$EXISTING_RELEASE" | jq -e '.id' >/dev/null 2>&1; then
			echo "Release for tag ${V} already exists, getting existing release ID..."
			RELEASE_ID=$(echo "$EXISTING_RELEASE" | jq -r '.id')
			echo "Using existing release ID: $RELEASE_ID"
		else
			echo "Creating new release for tag ${V}..."
			# create a new release with changelog body
			RELEASE_RESPONSE=$(curl -s -X POST -H "Content-Type: application/json" -H "Authorization: token ${GIT_TOKEN}" \
				-d "$(jq -n --arg tag "${V}" --arg commit "${TAG_COMMIT}" --arg name "${V}" --arg body "${RELEASE_BODY}" \
					'{tag_name: $tag, target_commitish: $commit, name: $name, body: $body, draft: false, prerelease: false}')" \
				"${GIT_URL}/api/v1/repos/${GIT_REPO_OWNER}/${GIT_REPO_NAME}/releases")

			echo "$RELEASE_RESPONSE" | jq .

			# Extract release ID from response
			RELEASE_ID=$(echo "$RELEASE_RESPONSE" | jq -r '.id')

			if [ "$RELEASE_ID" = "null" ] || [ -z "$RELEASE_ID" ]; then
				echo "Error: Failed to create release or extract release ID"
				exit 1
			fi

			echo "Release created with ID: $RELEASE_ID"
		fi

		# upload the binaries
		for FILE in build/*; do
			if [ ! -f "$FILE" ]; then
				continue # nothing built, e.g. a library with all BUILD_* false
			fi
			echo "Uploading ${FILE} to Gitea..."
			FILENAME=$(basename "${FILE}")
			curl -s -X POST -H "Authorization: token ${GIT_TOKEN}" \
				-F "attachment=@${FILE}" \
				"${GIT_URL}/api/v1/repos/${GIT_REPO_OWNER}/${GIT_REPO_NAME}/releases/${RELEASE_ID}/assets?name=${FILENAME}" | jq .
		done
	else
		echo "Skipping Gitea release creation, .gitea_env file not found."
	fi
}

# Auto-detect repo owner, name, and URL from git remote
REMOTE_URL=$(git remote get-url origin)
echo "Git remote URL: ${REMOTE_URL}"

# Extract repo path and base URL from remote (handles both HTTPS and SSH formats)
if [[ "$REMOTE_URL" =~ (.*)@([^:]+):(.+)\.git$ ]]; then
	GIT_HOST="${BASH_REMATCH[2]}"
	REPO_PATH="${BASH_REMATCH[3]}"
	GIT_URL="https://${GIT_HOST}"
elif [[ "$REMOTE_URL" =~ (https?://[^/]+)/(.+)\.git$ ]]; then
	GIT_URL="${BASH_REMATCH[1]}"
	REPO_PATH="${BASH_REMATCH[2]}"
else
	echo "Error: Could not parse git remote URL: ${REMOTE_URL}"
	exit 1
fi

GIT_REPO_OWNER=$(dirname "$REPO_PATH")
GIT_REPO_NAME=$(basename "$REPO_PATH")

# Auto-detect current branch
CURRENT_BRANCH=$(git branch --show-current)

echo "Detected Git URL: ${GIT_URL}"
echo "Detected repo: ${GIT_REPO_OWNER}/${GIT_REPO_NAME}"
echo "Current branch: ${CURRENT_BRANCH}"

# Create git tag if it doesn't exist, and push it if the remote doesn't have
# it yet (e.g. a tag created locally but never pushed): the GitHub release
# is created with --verify-tag.
if ! git rev-parse "${V}" >/dev/null 2>&1; then
	echo "Creating git tag: ${V}"
	git tag -a "${V}" -m "Release ${V}"
else
	echo "Git tag ${V} already exists locally"
fi
if git ls-remote --exit-code --tags origin "refs/tags/${V}" >/dev/null 2>&1; then
	echo "Git tag ${V} already exists on origin"
else
	echo "Pushing git tag ${V} to origin"
	git push origin "refs/tags/${V}"
fi

# Skip Gitea release creation if this is a GitHub repository
if [[ "$REMOTE_URL" =~ "github.com" ]]; then
	echo "Detected GitHub repository. Skipping Gitea release creation."
	echo "Using GitHub's release functionality instead."
	create_github_release
else
	create_gitea_release
fi

print_checksums
