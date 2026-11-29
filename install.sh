#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# Ed25519 release verification key. A release cannot replace this trust anchor.
release_public_key='i73NulhkVCI9IigFS5FqKFRqqM1NNAFx7df7oWuC7ac='

fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'HELP'
iLogView installer for Linux and Docker

  bash install.sh --check
  bash install.sh [--release VERSION] [--directory DIRECTORY]
                  [--url URL] [--port PORT] [--bind IP] [--project NAME]
                  [--tls self-signed|letsencrypt|external] [--email EMAIL]
                  [--https-port PORT] [--http-port PORT]
  bash install.sh --update [VERSION] [--directory DIRECTORY]

The default install directory is ~/ilogview. The default Docker project is ilogview.
--check lists any missing host requirements.
--release, also available as --version, selects a published version such as 0.1.0-beta.25.
A fresh install or --update without a version downloads the latest release.
--update preserves the admin password, data, and Docker volumes.

Run the first install in a terminal to set the admin password.
Requirements include Bash, Python 3.9+, curl, a local Docker Engine, Compose 2.20+, and Buildx.

Install example: bash ~/Downloads/install.sh --url http://192.168.1.50:8080
Update example:  cd "$HOME" && bash "$HOME/ilogview/install.sh" --update
HELP
}

check_host() {
    local gaps=() endpoint= compose_version= engine= major= minor= distro= architecture= program=
    distro=$(uname -s)
    architecture=$(uname -m)
    [[ "$distro" == Linux ]] || gaps+=("Linux (detected $distro)")
    case "$architecture" in x86_64|aarch64|arm64) ;; *) gaps+=("amd64 or arm64 architecture (detected $architecture)") ;; esac
    for program in curl mktemp; do
        command -v "$program" >/dev/null || gaps+=("$program")
    done
    if ! command -v python3 >/dev/null || ! python3 -c 'import sys; sys.exit(sys.version_info < (3, 9))'; then
        gaps+=("Python 3.9+")
    fi
    if ! command -v docker >/dev/null; then
        gaps+=("Docker Engine" "Docker Compose 2.20+" "Docker Buildx")
    else
        if [[ -z "${DOCKER_CONTEXT:-}" && -n "${DOCKER_HOST:-}" ]]; then
            endpoint=$DOCKER_HOST
        else
            endpoint=$(docker context inspect --format '{{(index .Endpoints "docker").Host}}' "${DOCKER_CONTEXT:-$(docker context show 2>/dev/null)}" 2>/dev/null) || endpoint=
        fi
        if [[ "$endpoint" != unix:///* ]]; then
            gaps+=("a local Docker context using a Unix socket")
        elif ! engine=$(docker info --format '{{.OSType}}' 2>/dev/null); then
            gaps+=("access to a running Docker Engine")
        elif [[ "$engine" != linux ]]; then
            gaps+=("Docker Engine running Linux containers")
        fi
        compose_version=$(docker compose version --short 2>/dev/null) || compose_version=
        if [[ "$compose_version" =~ ^v?([0-9]{1,4})\.([0-9]{1,4})(\.|$) ]]; then
            major=${BASH_REMATCH[1]} minor=${BASH_REMATCH[2]}
        fi
        if [[ -z "$major" ]] || ! ((10#$major > 2 || (10#$major == 2 && 10#$minor >= 20))); then
            gaps+=("Docker Compose 2.20+")
        fi
        docker buildx version >/dev/null 2>&1 || gaps+=("Docker Buildx")
    fi
    if ((${#gaps[@]})); then
        printf 'Missing iLogView requirements:\n' >&2
        printf ' - %s\n' "${gaps[@]}" >&2
        printf 'Docker installation guide: https://docs.docker.com/engine/install/\n' >&2
        return 1
    fi
    printf 'This host meets the iLogView requirements.\n'
}

write_helper() {
    cat > "$work/builder/bootstrap.py" <<'PY'
"""Verify a GitHub release in Docker and activate its host controls."""
from __future__ import annotations

import base64
import hashlib
import json
from pathlib import Path, PurePosixPath
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import zipfile

API = 'https://api.github.com/repos/dzikypl/iLogView/releases'
DOWNLOAD = 'https://github.com/dzikypl/iLogView/releases/download/'
VERSION = re.compile(r'(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})(?:-beta\.(0|[1-9][0-9]{0,8}))?')
SHA = re.compile(r'[a-f0-9]{64}')
MAX_ARCHIVE = 128 * 1024**2
MAX_EXPANDED = 1024**3
MAX_FILES = 50_000
MAX_JSON = 16 * 1024**2
CONTROL_NAMES = ('VERSION', 'compose.yaml', 'install.sh', 'docker/cleanup.sh', 'release.json', 'release.sig')
HOST_NAMES = set(CONTROL_NAMES) | {'runtime.sh', 'docker/image-id'}
BUILD_HEADER = ('x-runtime: &runtime\n'
                '  image: ${COMPOSE_PROJECT_NAME:-ilogview-core}:local\n'
                '  build:\n    context: .\n    dockerfile: Dockerfile\n')
STATE = '.ilogview-public'
RUNTIME = ('.docker.env', '.docker-tls')


def require(condition, message):
    if not condition:
        raise ValueError(message)


def version_key(value):
    match = VERSION.fullmatch(value)
    require(match is not None, 'Invalid release version.')
    major, minor, patch, beta = match.groups()
    return (int(major), int(minor), int(patch), beta is None, int(beta or 0))


def unique(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, 'Duplicate JSON key.')
        result[key] = value
    return result


def read_json(path):
    require(path.is_file() and not path.is_symlink() and path.stat().st_size <= MAX_JSON,
            'Invalid metadata file.')
    return json.loads(path.read_bytes(), object_pairs_hook=unique)


def digest(path):
    hasher = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            hasher.update(block)
    return hasher.hexdigest()


def download(url, destination, limit, *, api=False):
    command = ['curl', '--fail', '--silent', '--show-error', '--location', '--max-redirs', '4',
               '--proto', '=https', '--proto-redir', '=https', '--tlsv1.2', '--connect-timeout', '15',
               '--max-time', '300', '--user-agent', 'iLogView-Installer']
    if api:
        command.extend(['--header', 'Accept: application/vnd.github+json',
                        '--header', 'X-GitHub-Api-Version: 2022-11-28'])
    with subprocess.Popen(command + ['--', url], stdout=subprocess.PIPE) as transfer:
        try:
            with destination.open('wb') as output:
                size = 0
                for data in iter(lambda: transfer.stdout.read(1024 * 1024), b''):
                    size += len(data)
                    require(size <= limit, 'The release file exceeds the size limit.')
                    output.write(data)
            require(transfer.wait() == 0, 'The GitHub Releases download failed. Check your connection and confirm that the release is available.')
        finally:
            if transfer.poll() is None:
                transfer.kill()
    return size


def select_release(requested, path):
    if requested:
        version_key(requested)
        download(API + '/tags/v' + requested, path, MAX_JSON, api=True)
        release = read_json(path)
        require(release.get('tag_name') == 'v' + requested and release.get('draft') is False
                and release.get('published_at'), 'The selected release has not been published.')
        return requested, release
    selected = None
    for page in range(1, 21):
        download(f'{API}?per_page=100&page={page}', path, MAX_JSON, api=True)
        releases = read_json(path)
        require(isinstance(releases, list), 'Invalid release list.')
        for release in releases:
            tag = release.get('tag_name', '')
            if not tag.startswith('v') or not VERSION.fullmatch(tag[1:]):
                continue
            if release.get('draft') is False and release.get('published_at'):
                value = tag[1:]
                if selected is None or version_key(value) > version_key(selected[0]):
                    selected = (value, release)
        if len(releases) < 100:
            require(selected is not None, 'No iLogView releases have been published yet.')
            return selected
    raise ValueError('The release list is too long. Use --release to select a version.')


def release_asset(release, version, name, maximum):
    expected_url = f'{DOWNLOAD}v{version}/{name}'
    matches = [asset for asset in release['assets'] if asset.get('name') == name]
    require(len(matches) == 1, 'Missing or duplicate release asset: ' + name)
    asset = matches[0]
    require(asset.get('state') == 'uploaded' and asset.get('browser_download_url') == expected_url
            and type(asset.get('size')) is int and 0 < asset['size'] <= maximum,
            'Invalid release asset metadata: ' + name)
    return expected_url, asset['size']


def verify_signature(path, signature, key):
    require(signature.stat().st_size <= 128, 'Invalid release signature.')
    public = base64.b64decode(key, validate=True)
    signature_bytes = base64.b64decode(signature.read_bytes().strip(), validate=True)
    require(len(public) == 32 and len(signature_bytes) == 64, 'Invalid release key or signature.')
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        (directory / 'public.der').write_bytes(bytes.fromhex('302a300506032b6570032100') + public)
        (directory / 'signature').write_bytes(signature_bytes)
        outcome = subprocess.run(['openssl', 'pkeyutl', '-verify', '-pubin', '-keyform', 'DER',
                                  '-inkey', str(directory / 'public.der'), '-rawin', '-in', str(path),
                                  '-sigfile', str(directory / 'signature')], capture_output=True)
        require(outcome.returncode == 0, 'The release signature could not be verified with the iLogView key.')


def safe_path(name):
    path = PurePosixPath(name)
    require(bool(path.parts) and not path.is_absolute() and str(path) == name
            and '..' not in path.parts and '\\' not in name and ':' not in name
            and not any(ord(char) < 32 or ord(char) == 127 for char in name),
            'Unsafe path in the ZIP archive.')
    forbidden = {'.git', '.hg', '.svn', '.docker.env', '.docker-tls', '.docker-install.lock',
                 '.ilogview-bootstrap', STATE, 'auth.json', 'node_modules', 'tests', 'backups'}
    require(path.parts[0].casefold() != 'storage'
            and not any(part.casefold() in forbidden or part.casefold().startswith('.env') for part in path.parts)
            and not re.search(r'\.(?:key|pem|p8|sqlite3?|db|log)(?:$|[.-])', path.name, re.I),
            'Disallowed file in the ZIP archive.')
    return path


def extract_archive(archive, target):
    with zipfile.ZipFile(archive) as package:
        entries = package.infolist()
        require(0 < len(entries) <= MAX_FILES, 'Invalid number of files in the ZIP archive.')
        seen = {}
        expanded = 0
        for entry in entries:
            name = entry.orig_filename
            path = safe_path(name)
            mode = entry.external_attr >> 16
            require(not entry.is_dir() and stat.S_IFMT(mode) in (0, stat.S_IFREG)
                    and not (mode & 0o7000) and not (entry.flag_bits & 1),
                    'Unsupported file type, permissions, or encryption in the ZIP archive.')
            require(name.casefold() not in seen, 'Duplicate file name in the ZIP archive.')
            seen[name.casefold()] = path
            expanded += entry.file_size
            require(expanded <= MAX_EXPANDED, 'The ZIP archive exceeds the extracted size limit.')
        directories = {}
        for path in seen.values():
            for parent in path.parents:
                if parent == PurePosixPath('.'):
                    break
                folded = str(parent).casefold()
                require(folded not in seen and (folded not in directories or directories[folded] == parent),
                        'Conflicting file or directory names in the ZIP archive.')
                directories[folded] = parent
        target.mkdir(mode=0o700)
        for entry in entries:
            destination = target / entry.orig_filename
            destination.parent.mkdir(parents=True, exist_ok=True)
            with package.open(entry) as source, destination.open('xb') as output:
                shutil.copyfileobj(source, output)
            destination.chmod(0o755 if (entry.external_attr >> 16) & 0o111 else 0o644)


def validate_manifest(root, version, key):
    require(all((root / name).is_file() for name in ('release.json', 'release.sig')),
            'The ZIP archive is missing a signed manifest.')
    verify_signature(root / 'release.json', root / 'release.sig', key)
    manifest = read_json(root / 'release.json')
    prerelease = not version_key(version)[3]
    require(set(manifest) == {'schema', 'product', 'version', 'channel', 'prerelease', 'php', 'files'}
            and type(manifest['schema']) is int and manifest['schema'] == 1 and manifest['product'] == 'ilogview-core'
            and manifest['version'] == version and manifest['prerelease'] is prerelease
            and manifest['channel'] == ('beta' if prerelease else 'stable')
            and manifest['php'] == '>=8.3.0 <9.0.0' and isinstance(manifest['files'], dict),
            'The manifest does not match the selected iLogView release.')
    files = manifest['files']
    required = (set(CONTROL_NAMES) - {'release.json', 'release.sig'}) | {
        'Dockerfile', 'artisan', 'vendor/autoload.php', 'public/build/manifest.json',
        'docker/entrypoint.sh', 'docker/packaged-runtime',
    }
    actual = {path.relative_to(root).as_posix() for path in root.rglob('*') if path.is_file()}
    require(required <= set(files) and actual == set(files) | {'release.json', 'release.sig'},
            'The ZIP contents do not match the signed manifest.')
    for name, sha in files.items():
        target = root / safe_path(name)
        require(isinstance(sha, str) and SHA.fullmatch(sha) and digest(target) == sha,
                'File checksum does not match the manifest: ' + name)
    require((root / 'VERSION').read_text().strip() == version, 'The version in the ZIP archive does not match the selected release.')
    require((root / 'docker/packaged-runtime').read_text().strip() == '1', 'Unsupported release image format.')
    require((root / 'compose.yaml').read_bytes().startswith(BUILD_HEADER.encode()), 'Unsupported Docker Compose format in the release.')


def fetch(requested, key):
    workspace = Path('/workspace')
    version, release = select_release(requested, workspace / 'github-release.json')
    filename = f'ilogview-{version}.zip'
    signature = workspace / (filename + '.sig')
    archive = workspace / filename
    for path, maximum in ((archive, MAX_ARCHIVE), (signature, 128)):
        url, size = release_asset(release, version, path.name, maximum)
        require(download(url, path, size) == size, 'The downloaded release file is incomplete.')
    verify_signature(archive, signature, key)
    application = workspace / 'application'
    extract_archive(archive, application)
    validate_manifest(application, version, key)
    controls = {}
    for name in CONTROL_NAMES:
        path = application / name
        limit = 8 * 1024**2 if name == 'release.json' else 1024**2
        require(path.stat().st_size <= limit, 'A release control file exceeds the size limit.')
        controls[name] = base64.b64encode(path.read_bytes()).decode('ascii')
    print(json.dumps({'version': version, 'archive_sha256': digest(archive), 'controls': controls}))


def source_inventory(root):
    result = {}
    for path in root.iterdir():
        if path.name in RUNTIME or path.name == STATE:
            continue
        require(not path.is_symlink(), 'Found a symbolic link in the installation directory.')
        if path.name == 'docker':
            require(path.is_dir(), 'Invalid docker directory.')
            for file in path.iterdir():
                require(file.is_file() and not file.is_symlink(), 'Invalid file in the docker directory.')
                result[file.relative_to(root).as_posix()] = digest(file)
        else:
            require(path.is_file(), 'Unexpected directory in the installation: ' + path.name)
            result[path.name] = digest(path)
    return result


def validate_runtime(root):
    settings, tls = (root / name for name in RUNTIME)
    require(not settings.is_symlink() and (not settings.exists() or settings.is_file()), 'Invalid .docker.env file.')
    require(not tls.is_symlink() and (not tls.exists() or tls.is_dir()), 'Invalid .docker-tls directory.')
    if tls.exists():
        require(all(not path.is_symlink() and (path.is_dir() or path.is_file()) for path in tls.rglob('*')),
                'Invalid file in .docker-tls.')


def installed(root):
    require(root.is_dir() and not root.is_symlink(), 'The destination is not a managed iLogView installation.')
    state = read_json(root / STATE)
    require(set(state) == {'schema', 'version', 'archive_sha256', 'files'} and state['schema'] == 1
            and SHA.fullmatch(state['archive_sha256'])
            and set(state['files']) == HOST_NAMES,
            'The destination is not a managed iLogView installation.')
    version_key(state['version'])
    validate_runtime(root)
    require(source_inventory(root) == state['files'], 'The installed files have been modified locally.')
    return state


def initial_directory(root, script):
    require(root.is_dir() and not root.is_symlink(), 'Use a regular directory as the installation destination.')
    files = list(root.iterdir())
    if files:
        require(len(files) == 1 and files[0].name == 'install.sh'
                and files[0].is_file() and not files[0].is_symlink() and digest(files[0]) == digest(script),
                'The destination contains other files. Choose a separate installation directory.')


def current_installation(root, script):
    if not root.exists():
        return None
    if (root / STATE).exists():
        return installed(root)
    initial_directory(root, script)
    return None


def check_release(root, release, update, script):
    new_version = version_key(release['version'])
    require(SHA.fullmatch(release['archive_sha256']), 'Invalid archive checksum.')
    saved = current_installation(root, script)
    if saved:
        old_version = version_key(saved['version'])
        require(new_version >= old_version, 'Downgrading could damage application data.')
        if new_version == old_version:
            require(saved['archive_sha256'] == release['archive_sha256'], 'The published release has changed.')
        else:
            require(update, 'Use --update to install a newer release.')
    return release['version']


def activate(root, release, update, image_id, script):
    version = check_release(root, release, update, script)
    require(image_id.startswith('sha256:') and SHA.fullmatch(image_id[7:]), 'Invalid Docker image ID.')
    require(set(release['controls']) == set(CONTROL_NAMES), 'The release control files are incomplete.')
    work = Path(tempfile.mkdtemp(prefix='.ilogview-release-', dir=root.parent))
    stage = work / 'candidate'
    backup = work / 'previous'
    activated = False
    try:
        (stage / 'docker').mkdir(parents=True)
        for name, payload in release['controls'].items():
            path = stage / ('runtime.sh' if name == 'install.sh' else name)
            path.write_bytes(base64.b64decode(payload, validate=True))
            path.chmod(0o755 if name.endswith('.sh') else 0o644)
        shutil.copyfile(script, stage / 'install.sh')
        (stage / 'install.sh').chmod(0o755)
        compose = stage / 'compose.yaml'
        content = compose.read_text()
        require(content.startswith(BUILD_HEADER), 'Unsupported Docker Compose format in the release.')
        compose.write_text('x-runtime: &runtime\n  image: ' + image_id + '\n  pull_policy: never\n'
                           + content[len(BUILD_HEADER):])
        (stage / 'docker/image-id').write_text(image_id + '\n')
        state = {'schema': 1, 'version': version, 'archive_sha256': release['archive_sha256'],
                 'files': source_inventory(stage)}
        (stage / STATE).write_text(json.dumps(state, indent=2, sort_keys=True) + '\n')
        saved = current_installation(root, script)
        if state == saved:
            return
        if root.exists():
            if saved:
                for name in RUNTIME:
                    source = root / name
                    if source.is_dir():
                        shutil.copytree(source, stage / name)
                    elif source.is_file():
                        shutil.copy2(source, stage / name)
            root.rename(backup)
        try:
            stage.rename(root)
        except BaseException:
            if backup.exists():
                try:
                    backup.rename(root)
                except OSError as error:
                    raise RuntimeError('Activation was interrupted. The previous files are saved in ' + str(backup)) from error
            raise
        activated = True
    finally:
        if activated or not backup.exists():
            shutil.rmtree(work)


def show_port(root):
    from urllib.parse import urlsplit

    with (root / '.docker.env').open() as stream:
        for line in stream:
            if line.startswith('ILOGVIEW_URL='):
                url = urlsplit(line.rstrip('\n').partition('=')[2])
                print('Web panel port:', url.port or (443 if url.scheme == 'https' else 80))
                return
    raise ValueError('Could not read the saved web panel URL.')


def main():
    command, *arguments = sys.argv[1:]
    if command == 'fetch':
        fetch(*arguments)
    elif command == 'installed':
        state = current_installation(Path(arguments[0]), Path(arguments[1]))
        if state:
            print(state['version'])
    elif command == 'archive-hash':
        print(read_json(Path(arguments[0]))['archive_sha256'])
    elif command == 'port':
        show_port(Path(arguments[0]))
    else:
        root, controls, update = Path(arguments[0]), read_json(Path(arguments[1])), arguments[2] == 'true'
        if command == 'check':
            print(check_release(root, controls, update, Path(arguments[3])))
        elif command == 'activate':
            activate(root, controls, update, arguments[3], Path(arguments[4]))


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError, RuntimeError, zipfile.BadZipFile, KeyError, TypeError, AttributeError) as error:
        sys.exit('Error: ' + str(error))
PY
    cat > "$work/builder/Dockerfile" <<'DOCKERFILE'
FROM python:3.13-slim-bookworm
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl openssl \
    && rm -rf /var/lib/apt/lists/*
COPY bootstrap.py /usr/local/lib/ilogview/bootstrap.py
ENTRYPOINT ["python3", "/usr/local/lib/ilogview/bootstrap.py"]
DOCKERFILE
}

destination=
requested=
update=false
check=false
has_url=false
project=ilogview
port=8080
explicit_port=false
bind=0.0.0.0
runtime_args=()
select_version() {
    [[ -z "$requested" ]] || fail 'Specify the release version only once.'
    requested=${1#v}
    [[ "$requested" =~ ^(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})(-beta\.(0|[1-9][0-9]{0,8}))?$ ]] || fail 'Use the version format X.Y.Z or X.Y.Z-beta.N.'
}

if [[ "${1:-}" == --check ]]; then
    (($# == 1)) || fail 'Run --check on its own.'
    check=true
fi
while (($#)); do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --check) [[ "$check" == true ]] || fail 'Use --check as the only argument.'; shift ;;
        --update)
            [[ "$update" == false ]] || fail 'Specify --update only once.'
            update=true
            shift
            if (($#)) && [[ "$1" != -* ]]; then select_version "$1"; shift; fi ;;
        --release|--version|--directory|--url|--project|--port|--bind|--tls|--email|--https-port|--http-port)
            (($# >= 2)) && [[ -n "$2" && "$2" != --* ]] || fail "Missing value for $1."
            case "$1" in
                --release|--version) select_version "$2" ;;
                --directory) destination=$2 ;;
                --url) url=$2; has_url=true ;;
                --project) project=$2; runtime_args+=("$1" "$2") ;;
                --port) port=$2; explicit_port=true ;;
                --bind) bind=$2; runtime_args+=("$1" "$2") ;;
                *) runtime_args+=("$1" "$2") ;;
            esac
            shift 2 ;;
        *) fail "Unknown argument: $1. See --help." ;;
    esac
done

check_host
[[ "$check" == false ]] || exit 0

script_path=$(python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).resolve())' "${BASH_SOURCE[0]}")
[[ -f "$script_path" ]] || fail 'Save install.sh to a file, then run it with Bash.'
if [[ -z "$destination" ]]; then
    if [[ -f "${script_path%/*}/.ilogview-public" ]]; then
        destination=${script_path%/*}
    else
        destination="$HOME/ilogview"
    fi
fi
[[ "$destination" != *$'\n'* && ! -L "$destination" ]] || fail 'Invalid installation directory.'
destination=$(python3 - "$destination" <<'RESOLVE'
from pathlib import Path
import sys

destination = Path(sys.argv[1]).resolve()
if destination in (Path('/'), Path.home().resolve()) or '\n' in str(destination):
    sys.exit('Error: Choose a dedicated directory for iLogView.')
print(destination)
RESOLVE
)
[[ "$project" =~ ^[a-z0-9][a-z0-9_-]{0,50}$ ]] || fail 'Invalid Docker project name.'
[[ "$port" =~ ^[0-9]{1,5}$ ]] && ((10#$port >= 1 && 10#$port <= 65535)) || fail 'Enter a port between 1 and 65535.'
port=$((10#$port))

if [[ "$update" == true && ! -f "$destination/.ilogview-public" ]]; then
    fail 'No iLogView installation was found in the selected directory. For a fresh install, omit --update.'
fi
if [[ ! -f "$destination/.docker.env" && ( ! -t 0 || ! -t 1 ) ]]; then
    fail 'Run the first install in a terminal to set the admin password.'
fi
destination_parent=$(dirname -- "$destination")
mkdir -p -- "$destination_parent"
lock="$destination.install.lock"
mkdir -- "$lock" 2>/dev/null || fail "Another installer may be running. If it was interrupted, check the remaining lock: $lock"
work= volume=
finish() {
    local result=$?
    trap - EXIT
    [[ -z "$volume" ]] || docker volume rm "$volume" >/dev/null || true
    [[ -z "$work" ]] || rm -rf -- "$work"
    rmdir -- "$lock" 2>/dev/null || true
    exit "$result"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
work=$(CDPATH= cd -P -- "${TMPDIR:-/tmp}" && mktemp -d "${PWD%/}/ilogview-install.XXXXXXXX")
mkdir -- "$work/builder"
write_helper

if [[ -e "$destination" ]]; then
    if [[ "$update" == false && -z "$requested" ]]; then
        requested=$(python3 "$work/builder/bootstrap.py" installed "$destination" "$script_path")
    else
        python3 "$work/builder/bootstrap.py" installed "$destination" "$script_path" >/dev/null
    fi
fi

if [[ ! -f "$destination/.docker.env" ]]; then
    runtime_args+=(--project "$project")
    if [[ "$has_url" == false ]]; then
        address=$bind
        if [[ "$address" == 0.0.0.0 ]]; then
            address=
            if command -v ip >/dev/null; then
                address=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<NF;i++) if ($i=="src") {print $(i+1); exit}}' || true)
            fi
            if [[ -z "$address" ]] && command -v hostname >/dev/null; then
                address=$(hostname -I 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) {print $i; exit}}' || true)
            fi
        fi
        default_url="http://${address:-localhost}:$port"
        read -r -p "Enter the iLogView URL your iPhone can reach [$default_url]: " url
        url=${url:-$default_url}
        has_url=true
    fi
fi
if [[ "$has_url" == true ]]; then
    url=${url%/}
    [[ "$url" =~ ^https?://([a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?|\[[a-fA-F0-9:]+\])(:[0-9]{1,5})?$ ]] || fail 'Enter a full HTTP or HTTPS URL without a path.'
    if [[ "$url" == http://* && ! -f "$destination/.docker.env" ]]; then
        if [[ "$url" =~ :([0-9]{1,5})$ ]]; then
            url_port=${BASH_REMATCH[1]}
            if [[ "$explicit_port" == false ]]; then port=$url_port; fi
        elif [[ "$explicit_port" == false ]]; then
            port=80
        elif ((port != 80)); then
            url="$url:$port"
        fi
        explicit_port=true
    fi
    runtime_args+=(--url "$url")
fi
if [[ "$explicit_port" == true ]]; then runtime_args+=(--port "$port"); fi

printf 'Preparing the release verifier in Docker.\n'
docker buildx build --builder default --load --iidfile "$work/fetcher-id" "$work/builder"
fetcher=$(<"$work/fetcher-id")
[[ "$fetcher" =~ ^sha256:[a-f0-9]{64}$ ]] || fail 'Docker did not return an image ID for the release verifier.'
volume="ilogview-release-work-${work##*.}"
if docker volume inspect "$volume" >/dev/null 2>&1; then
    volume=
    fail 'Could not reserve a unique Docker volume for the release.'
fi
docker volume create --label org.ilogview.release-work=true "$volume" >/dev/null
run=(docker run --rm --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges)
write_mount="type=volume,source=$volume,target=/workspace"
read_mount="$write_mount,readonly"
printf 'Downloading and verifying the iLogView release in Docker.\n'
"${run[@]}" --mount "$write_mount" "$fetcher" fetch "$requested" "$release_public_key" > "$work/controls.json"
selected=$(python3 "$work/builder/bootstrap.py" check "$destination" "$work/controls.json" "$update" "$script_path")
archive_hash=$(python3 "$work/builder/bootstrap.py" archive-hash "$work/controls.json")
tag="ilogview-release:$archive_hash"

existing=$(docker image inspect --format '{{.Id}} {{index .Config.Labels "org.ilogview.release.archive"}}' "$tag" 2>/dev/null) || existing=
if [[ -z "$existing" ]]; then
    printf 'Building the iLogView %s image.\n' "$selected"
    "${run[@]}" --network none --mount "$read_mount" --entrypoint tar "$fetcher" -cf - -C /workspace/application . \
        | docker buildx build --builder default --load --tag "$tag" --label "org.ilogview.release.archive=$archive_hash" -
    existing=$(docker image inspect --format '{{.Id}} {{index .Config.Labels "org.ilogview.release.archive"}}' "$tag")
fi
read -r image_id image_hash <<< "$existing"
[[ "$image_id" =~ ^sha256:[a-f0-9]{64}$ && "$image_hash" == "$archive_hash" ]] || fail 'The Docker image does not match the verified archive.'
# Activation can replace the directory that contains the caller's working directory.
cd -P -- "$destination_parent"
python3 "$work/builder/bootstrap.py" activate "$destination" "$work/controls.json" "$update" "$image_id" "$script_path"
cd -P -- "$destination"
bash ./runtime.sh "${runtime_args[@]}"
printf '\niLogView %s — installation directory: %s\n' "$selected" "$destination"
python3 "$work/builder/bootstrap.py" port "$destination"
