#!/bin/bash
set -Eeuo pipefail
umask 077

# Ed25519 release verification key. A release cannot replace this trust anchor.
release_public_key='i73NulhkVCI9IigFS5FqKFRqqM1NNAFx7df7oWuC7ac='

fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'HELP'
iLogView installer for macOS and Docker

  bash install-macos.sh --check
  bash install-macos.sh [--release VERSION] [--directory DIRECTORY]
                  [--url URL] [--port PORT] [--bind IP] [--project NAME]
                  [--tls self-signed|letsencrypt|external] [--email EMAIL]
                  [--https-port PORT] [--http-port PORT]
  bash ~/ilogview/install.sh --update [VERSION] [--directory DIRECTORY]
  bash ~/ilogview/install.sh --rollback [--directory DIRECTORY]
  bash install.sh cleanup [--directory DIRECTORY] [--scope app|all]

The default install directory is ~/ilogview. The default Docker project is ilogview.
--check lists any missing host requirements.
--release, also available as --version, selects a published version such as 0.1.0-beta.28.
This installer supports 0.1.0-beta.26, 0.1.0-beta.27, and 0.1.0-beta.28.
It also supports beta.29 and compatible releases with the preview renderer.
A fresh install or --update without a version selects the latest release.
Upgrading requires confirmation in a terminal and offers a rollback backup.
--rollback restores the previous release and replaces current data with the backup.

After installing on macOS, use the saved installer at ~/ilogview/install.sh to
update or roll back. For a custom directory, use the install.sh saved there.

Run the first install in a terminal to set the admin password.
Requirements include an Intel or Apple Silicon Mac, Bash, curl,
Docker Desktop or Colima using a local Unix socket, Compose 2.20+, and Buildx.

Install example: bash ~/Downloads/install-macos.sh --url http://192.168.1.50:8080
Update example:  cd "$HOME" && bash "$HOME/ilogview/install.sh" --update
HELP
}

check_host() {
    local gaps=() endpoint= compose_version= engine= major= minor= distro= architecture= program=
    distro=$(uname -s)
    architecture=$(uname -m)
    [[ "$distro" == Darwin ]] || gaps+=("macOS (detected $distro)")
    case "$architecture" in x86_64|arm64) ;; *) gaps+=("amd64 or arm64 architecture (detected $architecture)") ;; esac
    for program in curl mktemp; do
        command -v "$program" >/dev/null || gaps+=("$program")
    done
    python_path=$(type -P python3 || true)
    if [[ "$distro" == Darwin && "$python_path" == /usr/bin/python3 ]] &&
        ! /usr/bin/xcode-select -p >/dev/null 2>&1; then
        python_path=
    fi
    if [[ -n "$python_path" ]]; then
        python_path=$("$python_path" -I -c 'import sys; sys.exit(1) if sys.version_info < (3, 9) else print(sys.executable)' 2>/dev/null) || python_path=
    fi
    if [[ -z "$python_path" ]]; then
        for program in tar stat; do
            command -v "$program" >/dev/null || gaps+=("$program")
        done
        if ! command -v sha256sum >/dev/null && ! command -v shasum >/dev/null; then
            gaps+=("sha256sum or shasum")
        fi
    fi
    if ! command -v docker >/dev/null; then
        gaps+=("Docker Desktop or Colima" "Docker Compose 2.20+" "Docker Buildx")
    else
        if [[ -z "${DOCKER_CONTEXT:-}" && -n "${DOCKER_HOST:-}" ]]; then
            endpoint=$DOCKER_HOST
        else
            endpoint=$(docker context inspect --format '{{(index .Endpoints "docker").Host}}' "${DOCKER_CONTEXT:-$(docker context show 2>/dev/null)}" 2>/dev/null) || endpoint=
        fi
        if [[ "$endpoint" != unix:///* ]]; then
            gaps+=("a local Docker context using a Unix socket")
        else
            export DOCKER_HOST="$endpoint"
            unset DOCKER_CONTEXT BUILDX_BUILDER
            if ! engine=$(docker info --format '{{.OSType}}' 2>/dev/null); then
                gaps+=("access to a running Docker Engine")
            elif [[ "$engine" != linux ]]; then
                gaps+=("Docker Engine running Linux containers")
            fi
        fi
        compose_version=$(docker compose version --short 2>/dev/null) || compose_version=
        if [[ "$compose_version" =~ ^v?([0-9]{1,4})\.([0-9]{1,4})(\.|$) ]]; then
            major=${BASH_REMATCH[1]} minor=${BASH_REMATCH[2]}
        fi
        if [[ -z "$major" ]] || ! ((10#$major > 2 || (10#$major == 2 && 10#$minor >= 20))); then
            gaps+=("Docker Compose 2.20+")
        fi
        if [[ "$rollback" == false && "$cleanup" == false ]]; then
            docker buildx version >/dev/null 2>&1 || gaps+=("Docker Buildx")
        fi
    fi
    if ((${#gaps[@]})); then
        printf 'Missing iLogView requirements:\n' >&2
        printf ' - %s\n' "${gaps[@]}" >&2
        printf 'Start Docker Desktop or Colima and select its local Docker context.\n' >&2
        return 1
    fi
    printf 'This host meets the iLogView requirements.\n'
}

installer_python() { "$python_path" -I -B "$@"; }

prepare_python() {
    [[ -z "$python_path" ]] || return 0
    local platform checksum name archive cache cached entry_mode
    case "$(uname -s):$(uname -m)" in
        Linux:aarch64|Linux:arm64)
            platform=aarch64-unknown-linux-gnu
            checksum=6ba18019c976442543df14609e3c8d32943a85dff417900cea3fc9290a61748d ;;
        Linux:x86_64)
            platform=x86_64-unknown-linux-gnu
            checksum=ff74eb4cbfedf13968cb04545b4626bbcd1c05bf976f7dbaa625cb5143ef44b7 ;;
        Darwin:arm64)
            platform=aarch64-apple-darwin
            checksum=d48c41b0e03bb060c3a87e18b00e4b1947671fb0286fa6c9066e1637f40c82c8 ;;
        Darwin:x86_64)
            platform=x86_64-apple-darwin
            checksum=f42a1c210e73a27dcbecb5bafc0ef6733b5d9f2606c73fc714ecef3e3428cfc0 ;;
    esac
    name="cpython-3.13.18+20261215-$platform-install_only_stripped.tar.gz"
    cache="$HOME/.ilogview-installer-cache"
    if [[ ! -e "$cache" && ! -L "$cache" ]]; then
        mkdir -m 700 -- "$cache" || [[ -d "$cache" ]] || fail 'Could not create the installer cache.'
    fi
    [[ -d "$cache" && ! -L "$cache" && -O "$cache" ]] || fail 'Invalid installer cache directory.'
    if [[ $(uname -s) == Darwin ]]; then entry_mode=$(stat -f '%Lp' "$cache")
    else entry_mode=$(stat -c '%a' -- "$cache"); fi
    [[ "$entry_mode" == 700 ]] || fail 'The installer cache directory must have permissions 0700.'

    python_work=$(mktemp -d "$cache/.python-runtime.XXXXXXXX")
    archive="$python_work/$name"
    cached="$cache/$name"
    [[ ! -L "$cached" && ( ! -e "$cached" || -f "$cached" ) ]] || fail 'Invalid cached installer runtime.'
    if [[ -f "$cached" ]]; then
        cp -- "$cached" "$archive"
    else
        printf 'Downloading the installer runtime.\n'
        curl -q --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --connect-timeout 10 --max-time 180 \
            --max-filesize 40000000 -o "$archive" \
            "https://github.com/astral-sh/python-build-standalone/releases/download/20261215/$name" ||
            fail 'Could not download the installer runtime. Use the retained archive for offline rollback.'
    fi
    local hash
    if command -v sha256sum >/dev/null; then hash=$(sha256sum < "$archive")
    else hash=$(shasum -a 256 < "$archive"); fi
    [[ "${hash%% *}" == "$checksum" ]] || fail 'The installer runtime checksum is invalid.'

    tar -xzf "$archive" --no-same-owner -C "$python_work"
    python_path="$python_work/python/bin/python3"
    installer_python -c 'import fcntl, hashlib, pathlib, ssl, tarfile, zipfile' || fail 'Could not start the installer runtime.'
    if [[ ! -f "$cached" ]]; then
        python_cache_tmp=$(mktemp "$cache/.python.XXXXXXXX")
        cp -- "$archive" "$python_cache_tmp"
        mv -f -- "$python_cache_tmp" "$cached"
        python_cache_tmp=
    fi
}

write_helper() {
    cat > "$work/builder/bootstrap.py" <<'PY'
"""Verify a GitHub release in Docker and activate its host controls."""
from __future__ import annotations

import base64
import fcntl
import hashlib
import json
import os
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
PREVIEW_CONTROL = 'docker/preview-seccomp.json'
PREVIEW_IMAGE = 'docker/preview-image-id'
PREVIEW_HEADER = ('  preview:\n    image: ${COMPOSE_PROJECT_NAME:-ilogview-core}:preview\n'
                  '    build:\n      context: ./renderer\n')
PREVIEW_SERVICE = 'preview'
PREVIEW_VOLUME = 'preview_socket'


def host_names(files):
    return HOST_NAMES | ({PREVIEW_CONTROL, PREVIEW_IMAGE} if PREVIEW_CONTROL in files else set())


def preview_image(root):
    path = root / PREVIEW_IMAGE
    if not path.exists():
        return None
    image = path.read_text().strip()
    require(RB_IMAGE.fullmatch(image), 'The installed preview image ID is invalid.')
    return image


def preview_header(image):
    return f'  preview:\n    image: {image}\n    pull_policy: never\n'
BUILD_HEADER = ('x-runtime: &runtime\n'
                '  image: ${COMPOSE_PROJECT_NAME:-ilogview-core}:local\n'
                '  build:\n    context: .\n    dockerfile: Dockerfile\n')
STATE = '.ilogview-public'
RUNTIME = ('.docker.env', '.docker-tls')
PHASES = {'prepared', 'ready', 'runtime', 'completed', 'rollback'}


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
    extras = (PREVIEW_CONTROL,) if (application / PREVIEW_CONTROL).is_file() else ()
    for name in (*CONTROL_NAMES, *extras):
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
            and set(state['files']) == host_names(state['files']),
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
    controls = release['controls']
    runtime = hashlib.sha256(base64.b64decode(controls['install.sh'], validate=True)).hexdigest()
    compose = hashlib.sha256(base64.b64decode(controls['compose.yaml'], validate=True)).hexdigest()
    macos_runtime_mode(runtime, compose)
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


def sync_path(path):
    with path.open('rb') as stream:
        os.fsync(stream.fileno())


def sync_directory(path):
    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def sync_tree(root):
    for path in root.rglob('*'):
        if path.is_file():
            sync_path(path)
    for directory, _, _ in os.walk(root, topdown=False):
        sync_directory(Path(directory))


def operation_directory(root):
    return root.with_name(root.name + '.install-update')


def private_directory(path):
    entry = path.lstat()
    require(stat.S_ISDIR(entry.st_mode) and entry.st_uid == os.geteuid()
            and stat.S_IMODE(entry.st_mode) == 0o700, 'Invalid installer operation directory.')


def journal_load(root):
    directory = operation_directory(root)
    if not directory.exists() and not directory.is_symlink():
        return None
    private_directory(directory)
    record = read_json(directory / 'state.json')
    require(set(record) == {'phase', 'source', 'target', 'backup', 'archive', 'previous_snapshot'}
            and record['phase'] in PHASES and record['backup'] in ('yes', 'no')
            and (record['archive'] == '-' or SHA.fullmatch(record['archive']))
            and isinstance(record['previous_snapshot'], str)
            and '\n' not in record['previous_snapshot'],
            'Invalid installer operation metadata.')
    target = version_key(record['target'])
    if record['source'] != '-':
        require(version_key(record['source']) <= target, 'Invalid installer operation versions.')
    return record


def journal_write(root, phase, source, target, backup, archive, previous_snapshot):
    directory = operation_directory(root)
    existing = journal_load(root)
    record = {'phase': phase, 'source': source, 'target': target, 'backup': backup,
              'archive': archive, 'previous_snapshot': previous_snapshot}
    if existing is None:
        temporary = Path(tempfile.mkdtemp(prefix='.ilogview-operation-', dir=root.parent))
    else:
        require(all(existing[key] == record[key] for key in record if key != 'phase'),
                'The pending installer operation has changed.')
        temporary = directory
    fd, filename = tempfile.mkstemp(prefix='.state-', dir=temporary)
    try:
        with os.fdopen(fd, 'w') as stream:
            json.dump(record, stream)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(filename, temporary / 'state.json')
        sync_directory(temporary)
        if existing is None:
            temporary.rename(directory)
            sync_directory(root.parent)
    finally:
        Path(filename).unlink(missing_ok=True)
        if existing is None and temporary.exists():
            shutil.rmtree(temporary)


def journal_clear(root):
    directory = operation_directory(root)
    if journal_load(root) is None:
        return
    # Hide the operation atomically before disposing of any old controls.
    with tempfile.TemporaryDirectory(prefix='.ilogview-completed-', dir=root.parent) as tmp:
        directory.rename(Path(tmp) / 'operation')
        sync_directory(root.parent)


def operation_lock(root, descriptor):
    entry = os.fstat(descriptor)
    lock = root.with_name(root.name + '.install-operation.lock')
    expected = lock.lstat()
    require(stat.S_ISREG(entry.st_mode) and entry.st_uid == os.geteuid()
            and stat.S_IMODE(entry.st_mode) == 0o600 and entry.st_nlink == 1
            and (entry.st_dev, entry.st_ino) == (expected.st_dev, expected.st_ino),
            'Invalid installer lock file.')
    try:
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        raise ValueError('Another installer is running for this installation.') from None
    legacy = root.with_name(root.name + '.install.lock')
    guard = root.with_name(root.name + '.install-operation.lock').name
    if legacy.is_symlink() and os.readlink(legacy) == guard:
        return
    try:
        legacy.symlink_to(guard)
    except FileExistsError:
        raise ValueError('An earlier installer may still be running. Check its lock at ' + str(legacy)) from None


def recover_activation(root, script, record):
    work = operation_directory(root) / 'activation'
    if not work.exists() and not work.is_symlink():
        return
    private_directory(work)
    previous = work / 'previous'
    if not root.exists() and previous.exists():
        state = current_installation(previous, script)
        require((state['version'] if state else '-') == record['source'],
                'The interrupted activation does not match the installer operation.')
        previous.rename(root)
        sync_directory(root.parent)
    shutil.rmtree(work)
    sync_directory(work.parent)


def recover_runtime_lock(root):
    lock = root / '.docker-install.lock'
    if lock.exists() or lock.is_symlink():
        require(root.is_dir() and not root.is_symlink(), 'Invalid installation directory.')
        private_directory(lock)
        lock.rmdir()


def activate(root, release, update, image_id, script, renderer, managed_operation=False):
    version = check_release(root, release, update, script)
    require(image_id.startswith('sha256:') and SHA.fullmatch(image_id[7:]), 'Invalid Docker image ID.')
    with_preview = PREVIEW_CONTROL in release['controls']
    required = set(CONTROL_NAMES) | ({PREVIEW_CONTROL} if with_preview else set())
    require(set(release['controls']) == required and bool(renderer) == with_preview
            and (not renderer or RB_IMAGE.fullmatch(renderer)), 'The release control files or image IDs are invalid.')
    if managed_operation:
        work = operation_directory(root) / 'activation'
        work.mkdir(mode=0o700)
        sync_directory(work.parent)
    else:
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
        if with_preview:
            require(content.count(PREVIEW_HEADER) == 1, 'Unsupported preview service configuration.')
            content = content.replace(PREVIEW_HEADER, preview_header(renderer), 1)
            (stage / PREVIEW_IMAGE).write_text(renderer + '\n')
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
        sync_tree(stage)
        if root.exists():
            root.rename(backup)
            sync_directory(work)
            sync_directory(root.parent)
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
        sync_directory(work)
        sync_directory(root.parent)
    finally:
        if activated or not backup.exists():
            shutil.rmtree(work)


# A slot is published by replacing its pointer after all snapshot files are durable.
RB_VOLUMES = ('storage', 'database', 'config', 'modules', 'caddy_data', 'caddy_config')
RB_SERVICES = ('app', 'modules', 'queue', 'reverb', 'live', 'caddy')
RB_PROJECT = re.compile(r'[a-z0-9][a-z0-9_-]{0,50}')
RB_GENERATION = re.compile(r'copy-[a-f0-9]{32}')
RB_IMAGE = re.compile(r'sha256:[a-f0-9]{64}')
RB_LABEL = 'com.docker.compose.'
RB_RESTORE_LABEL = 'org.ilogview.rollback'


class RollbackCaptureCancelled(RuntimeError):
    pass


def rb_private(path, directory=False):
    import os

    info = path.lstat()
    require((stat.S_ISDIR(info.st_mode) if directory else stat.S_ISREG(info.st_mode))
            and info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == (0o700 if directory else 0o600)
            and (directory or info.st_nlink == 1), 'Unsafe rollback checkpoint path: ' + str(path))
    return info


def rb_exists(path):
    return path.exists() or path.is_symlink()


def rb_sync(path):
    import os

    with path.open('rb') as stream:
        os.fsync(stream.fileno())


def rb_sync_directory(path):
    import os

    fd = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def rb_write(path, data):
    import os

    # Replacement keeps readers on an intact record if the process is interrupted.
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix='.write-', delete=False) as temporary:
        temp = Path(temporary.name)
        try:
            temporary.write(data)
            temporary.flush()
            os.fsync(temporary.fileno())
            temp.replace(path)
            rb_sync_directory(path.parent)
        finally:
            temp.unlink(missing_ok=True)


def rb_write_json(path, value):
    rb_write(path, (json.dumps(value, sort_keys=True) + '\n').encode())


def rb_json(path):
    rb_private(path)
    return read_json(path)


def rb_slot(root, create=False):
    import os

    require(root.is_absolute() and root.parent.resolve() == root.parent
            and root != Path('/') and root != Path.home().resolve() and not root.is_symlink(),
            'Choose a dedicated installation directory for rollback.')
    slot = root.with_name(root.name + '.rollback')
    identity = {'schema': 1, 'root': str(root), 'owner': os.geteuid()}
    if not rb_exists(slot) and create:
        candidate = Path(tempfile.mkdtemp(dir=root.parent, prefix='.ilogview-rollback-slot-'))
        try:
            rb_write_json(candidate / 'location.json', identity)
            require(not rb_exists(slot), 'The rollback directory appeared while preparing the checkpoint.')
            candidate.rename(slot)
            rb_sync_directory(root.parent)
        finally:
            if candidate.exists():
                shutil.rmtree(candidate)
    if not rb_exists(slot):
        return None
    rb_private(slot, directory=True)
    require(rb_json(slot / 'location.json') == identity, 'The rollback checkpoint belongs to a different installation directory.')
    return slot


def rb_command(arguments, *, cwd=None, env=None, stdin=None, stdout=None, allowed_failure=False, operation=None):
    result = subprocess.run(arguments, cwd=cwd, env=env, stdin=stdin, stdout=stdout or subprocess.PIPE,
                            stderr=subprocess.PIPE, check=False)
    require(allowed_failure or result.returncode == 0,
            'Docker operation failed: ' + (operation or ' '.join(arguments[:3])) + '.')
    return result


def rb_docker(*arguments, **kwargs):
    return rb_command(['docker', *arguments], **kwargs)


def rb_docker_json(*arguments):
    return json.loads(rb_docker(*arguments).stdout)


def rb_daemon():
    daemon = rb_docker('info', '--format', '{{.ID}}').stdout.decode().strip()
    require(re.fullmatch(r'[A-Za-z0-9:-]{8,128}', daemon) is not None, 'Could not identify the local Docker daemon.')
    return daemon


def rb_settings(root):
    from urllib.parse import urlsplit
    from ipaddress import IPv4Address

    validate_runtime(root)
    path = root / '.docker.env'
    require(path.is_file() and path.stat().st_size <= 64 * 1024, 'Installation settings are missing or invalid.')
    keys = {'COMPOSE_PROJECT_NAME', 'ILOGVIEW_URL', 'ILOGVIEW_PORT', 'ILOGVIEW_BIND', 'ILOGVIEW_APP_BIND',
            'ILOGVIEW_TLS_MODE', 'ILOGVIEW_TLS_EMAIL', 'ILOGVIEW_HTTPS_PORT', 'ILOGVIEW_HTTP_PORT',
            'ILOGVIEW_SECURE_COOKIE', 'ILOGVIEW_CATALOG_URL'}
    values = {}
    for line in path.read_text().splitlines():
        if line and not line.startswith('#'):
            key, equals, value = line.partition('=')
            require(equals and key in keys and key not in values, 'Invalid installation settings for rollback.')
            values[key] = value
    project = values.get('COMPOSE_PROJECT_NAME', '')
    url = values.get('ILOGVIEW_URL', '')
    require(RB_PROJECT.fullmatch(project) and re.fullmatch(r'https?://(?:[A-Za-z0-9.-]+|\[[a-fA-F0-9:]+\])(?::[0-9]{1,5})?', url),
            'Invalid Docker project or web address in the installation settings.')
    parsed = urlsplit(url)
    require(parsed.hostname and parsed.port != 0, 'Invalid web address in the installation settings.')
    tls = values.get('ILOGVIEW_TLS_MODE') or ('external' if parsed.scheme == 'https' else 'none')
    require(tls in (('external', 'self-signed', 'letsencrypt') if parsed.scheme == 'https' else ('none',)),
            'Invalid TLS mode in the installation settings.')
    bind = str(IPv4Address(values.get('ILOGVIEW_BIND', '0.0.0.0')))
    app_bind = str(IPv4Address(values.get('ILOGVIEW_APP_BIND', bind)))
    for field, default in [('ILOGVIEW_PORT', '8080'), ('ILOGVIEW_HTTPS_PORT', '443'), ('ILOGVIEW_HTTP_PORT', '80')]:
        require(re.fullmatch(r'[0-9]{1,5}', values.get(field, default)) and 0 < int(values.get(field, default)) <= 65535,
                'Invalid port in the installation settings.')
    if tls in ('self-signed', 'letsencrypt'):
        require((root / '.docker-tls/Caddyfile').is_file(), 'The saved Caddyfile is missing.')
        if tls == 'self-signed':
            require((root / '.docker-tls/root.crt').is_file(), 'The saved Caddy root certificate is missing.')
    return {'project': project, 'url': url, 'tls': tls, 'bind': bind, 'app_bind': app_bind,
            'port': int(values.get('ILOGVIEW_PORT', '8080')), 'https_port': int(values.get('ILOGVIEW_HTTPS_PORT', '443'))}


def rb_compose(root, project, *arguments, override=None):
    import os

    environment = {key: value for key, value in os.environ.items()
                   if not key.startswith(('COMPOSE_', 'ILOGVIEW_'))}
    command = ['compose', '--project-directory', str(root), '--env-file', str(root / '.docker.env'),
               '-f', str(root / 'compose.yaml'), '-p', project, '--profile', 'tls', '--profile', 'setup']
    if override is not None:
        command.extend(['-f', str(override)])
    return rb_docker(*command, *arguments, cwd=root, env=environment,
                     operation='Compose ' + arguments[0] + ' for ' + project)


def rb_config(root, settings):
    config = json.loads(rb_compose(root, settings['project'], 'config', '--format', 'json').stdout)
    project = settings['project']
    renderer = preview_image(root)
    services = {*RB_SERVICES, 'init'} | ({PREVIEW_SERVICE} if renderer else set())
    volumes = {*RB_VOLUMES} | ({PREVIEW_VOLUME} if renderer else set())
    require(set(config['services']) == services and set(config['volumes']) == volumes
            and all(config['volumes'][name]['name'] == f'{project}_{name}' for name in volumes)
            and (not renderer or config['services'][PREVIEW_SERVICE]['image'] == renderer),
            'The installed Docker Compose layout is incompatible with rollback.')
    return config


def rb_controls(root, *, interrupted=False):
    require(root.is_dir() and not root.is_symlink(), 'The installation path is not a managed directory.')
    state = read_json(root / STATE)
    require(set(state) == {'schema', 'version', 'archive_sha256', 'files'} and state['schema'] == 1
            and SHA.fullmatch(state['archive_sha256']) and set(state['files']) == host_names(state['files']),
            'The installation has invalid release metadata.')
    version_key(state['version'])
    validate_runtime(root)
    actual = set(path.name for path in root.iterdir())
    if interrupted and '.docker-install.lock' in actual:
        lock = root / '.docker-install.lock'
        rb_private(lock, directory=True)
        require(not any(lock.iterdir()), 'The previous runtime installer left an unexpected lock.')
        actual.remove(lock.name)
    names = host_names(state['files'])
    allowed = {name.split('/', 1)[0] for name in names} | {STATE, *RUNTIME}
    docker_names = {Path(name).name for name in names if name.startswith('docker/')}
    require(actual <= allowed and all(not (root / name).is_symlink() for name in actual)
            and (root / 'docker').is_dir() and {path.name for path in (root / 'docker').iterdir()} == docker_names,
            'The installation directory contains unexpected files or links.')
    for name in names:
        item = root / name
        require(item.is_file() and not item.is_symlink() and digest(item) == state['files'][name],
                'A managed installation file was modified: ' + name)
    image = (root / 'docker/image-id').read_text().strip()
    require(RB_IMAGE.fullmatch(image), 'The installed release image ID is invalid.')
    signed = read_json(root / 'release.json')
    require(signed['product'] == 'ilogview-core' and signed['version'] == state['version']
            and (root / 'VERSION').read_text().strip() == state['version'], 'The installed release version is inconsistent.')
    for signed_name, local in [('install.sh', 'runtime.sh'), ('VERSION', 'VERSION'), ('docker/cleanup.sh', 'docker/cleanup.sh')]:
        require(signed['files'][signed_name] == state['files'][local], 'Installed release controls do not match the release manifest.')
    compose_header = f'x-runtime: &runtime\n  image: {image}\n  pull_policy: never\n'.encode()
    compose = (root / 'compose.yaml').read_bytes()
    require(compose.startswith(compose_header), 'The installed application image does not match Compose.')
    if PREVIEW_IMAGE in names:
        header = preview_header(preview_image(root)).encode()
        require(compose.count(header) == 1 and signed['files'].get(PREVIEW_CONTROL) == state['files'][PREVIEW_CONTROL],
                'The installed preview service does not match the release manifest.')
        compose = compose.replace(header, PREVIEW_HEADER.encode(), 1)
    original = BUILD_HEADER.encode() + compose[len(compose_header):]
    require(hashlib.sha256(original).hexdigest() == signed['files']['compose.yaml'],
            'Installed Compose controls do not match the release manifest.')
    return state, image


def rb_containers(root, project):
    ids = rb_docker('ps', '-aq', '--no-trunc', '--filter', 'label=' + RB_LABEL + 'project=' + project).stdout.decode().split()
    results = rb_docker_json('container', 'inspect', *ids) if ids else []
    services = set()
    for container in results:
        labels = container['Config'].get('Labels') or {}
        service = labels.get(RB_LABEL + 'service')
        config = labels.get(RB_LABEL + 'project.config_files', '')
        expected = str(root / 'compose.yaml')
        override = str(root.with_name(root.name + '.rollback') / 'restore-compose.yaml')
        require(labels.get(RB_LABEL + 'project') == project
                and labels.get(RB_LABEL + 'project.working_dir') == str(root)
                and config in (expected, expected + ',' + override) and service in {*RB_SERVICES, PREVIEW_SERVICE, 'init'},
                'The Docker project has a container from a different installation.')
        if labels.get(RB_LABEL + 'oneoff', '').lower() != 'true':
            require(service in (*RB_SERVICES, PREVIEW_SERVICE) and service not in services and labels.get(RB_LABEL + 'container-number') == '1',
                    'The Docker project has an unexpected service or replica.')
            services.add(service)
        for mount in container.get('Mounts', []):
            if mount['Type'] == 'volume':
                if service == PREVIEW_SERVICE or mount['Name'] == f'{project}_{PREVIEW_VOLUME}':
                    require(service in (PREVIEW_SERVICE, 'app') and mount['Name'] == f'{project}_{PREVIEW_VOLUME}'
                            and mount['Destination'] == '/run/ilogview-preview' and mount['RW'] == (service == PREVIEW_SERVICE),
                            'A service mounts the preview socket volume incorrectly.')
                else:
                    require(mount['Name'] in {f'{project}_{name}' for name in RB_VOLUMES},
                            'A Docker service mounts a volume outside this installation.')
            elif mount['Type'] == 'bind':
                require(service == 'caddy' and mount['Source'] == str(root / '.docker-tls/Caddyfile') and not mount['RW'],
                        'A Docker service mounts a host path outside this installation.')
    return results


def rb_service(container):
    return container['Config']['Labels'][RB_LABEL + 'service']


def rb_oneoff(container):
    return container['Config']['Labels'].get(RB_LABEL + 'oneoff', '').lower() == 'true'


def rb_running(container):
    return container['State']['Running'] or container['State']['Restarting']


def module_services(root):
    settings = rb_settings(root)
    _, image = rb_controls(root)
    containers = {rb_service(item): item for item in rb_containers(root, settings['project']) if not rb_oneoff(item)}
    names = ('app', 'modules', 'reverb', 'live')
    require(all(name in containers and containers[name]['State']['Running'] and containers[name]['Image'] == image
                for name in names), 'Start the managed application, module worker, Reverb and Live before updating modules.')
    for service in names:
        mounted = {item['Destination']: item.get('Name') for item in containers[service]['Mounts']}
        expected = {'/var/www/html/storage': 'storage', **{f'/var/lib/ilogview/{name}': name for name in ('database', 'modules', 'config')}}
        require(all(mounted.get(path) == f'{settings["project"]}_{volume}' for path, volume in expected.items()),
                'Managed Docker services do not share the expected persistent volumes.')
    print(*(containers[name]['Id'] for name in ('app', 'reverb', 'live')))


def rb_volume_inventory(project, containers):
    allowed = {f'{project}_{name}' for name in (*RB_VOLUMES, PREVIEW_VOLUME)}
    named = set(rb_docker('volume', 'ls', '-q').stdout.decode().split())
    owned = set(rb_docker('volume', 'ls', '-q', '--filter', 'label=' + RB_LABEL + 'project=' + project).stdout.decode().split())
    require(owned <= allowed and (named & allowed) == owned, 'Docker volume names or ownership do not match this installation.')
    found = rb_docker_json('volume', 'inspect', *sorted(owned)) if owned else []
    inventory = {name: None for name in (*RB_VOLUMES, PREVIEW_VOLUME)}
    ids = {container['Id'] for container in containers}
    for item in found:
        name = item['Name'].removeprefix(project + '_')
        labels = item['Labels'] or {}
        require(item['Driver'] == 'local' and item['Scope'] == 'local' and not item['Options']
                and labels.get(RB_LABEL + 'project') == project and labels.get(RB_LABEL + 'volume') == name,
                'Docker volume uses an unsupported driver, location, or identity: ' + name)
        users = rb_docker('ps', '-aq', '--no-trunc', '--filter', 'volume=' + item['Name']).stdout.decode().split()
        require(set(users) <= ids, 'Another Docker container uses the installation volume: ' + name)
        inventory[name] = {'created': item.get('CreatedAt', ''), 'labels': labels}
    # Compose reuses this network by name. Check its labels and every attached container.
    networks = set(rb_docker('network', 'ls', '--format', '{{.Name}}').stdout.decode().split())
    network = project + '_default'
    if network in networks:
        item, = rb_docker_json('network', 'inspect', network)
        labels = item['Labels'] or {}
        require(item['Name'] == network and item['Driver'] == 'bridge'
                and labels.get(RB_LABEL + 'project') == project and labels.get(RB_LABEL + 'network') == 'default'
                and set(item.get('Containers') or {}) <= ids,
                'The default Docker network is shared or belongs to a different installation.')
    return inventory


def rb_stop(containers):
    running = [item for item in containers if rb_running(item)]
    require(not any(item['State'].get('Paused') for item in running),
            'Resume the paused iLogView container before continuing.')
    ingress = {'caddy', 'app'}
    # Keep configured stop timeouts but wait for writers concurrently after closing ingress.
    for services in (ingress, (set(RB_SERVICES) | {PREVIEW_SERVICE, 'init'}) - ingress):
        ids = [item['Id'] for item in running if rb_service(item) in services]
        if ids:
            rb_docker('stop', *ids, operation='stop iLogView Docker services')


def rb_images(state, image, config, containers, settings, inventory):
    app, = rb_docker_json('image', 'inspect', image)
    require(app['Id'] == image and (app['Config'].get('Labels') or {}).get('org.ilogview.release.archive') == state['archive_sha256'],
            'The local image does not match the installed verified iLogView release.')
    renderer = config['services'].get(PREVIEW_SERVICE, {}).get('image')
    if renderer:
        preview, = rb_docker_json('image', 'inspect', renderer)
        require(preview['Id'] == renderer and (preview['Config'].get('Labels') or {}).get('org.ilogview.release.archive') == state['archive_sha256'],
                'The preview image does not match the installed verified iLogView release.')
    require(all(container['Image'] == (renderer if rb_service(container) == PREVIEW_SERVICE else image)
                for container in containers if rb_service(container) != 'caddy' and not rb_oneoff(container)),
            'The iLogView containers do not all use the installed release. Resolve the incomplete update before capturing another checkpoint.')
    caddy = None
    reference = config['services']['caddy']['image']
    if settings['tls'] in ('self-signed', 'letsencrypt') or any(inventory[name] for name in RB_VOLUMES[4:]):
        service = next((container for container in containers if rb_service(container) == 'caddy' and not rb_oneoff(container)), None)
        local = service['Image'] if service else reference
        result = rb_docker('image', 'inspect', local, allowed_failure=True)
        if result.returncode == 0:
            saved, = json.loads(result.stdout)
            caddy = saved['Id']
            require(RB_IMAGE.fullmatch(caddy), 'The local Caddy image ID is invalid.')
        else:
            raise ValueError('The local Caddy image is missing.')
    return {'app': image, 'caddy': caddy, 'caddy_reference': reference, 'preview': renderer}


def rb_saved_images(images):
    return {image for key in ('app', 'caddy', 'preview') if (image := images.get(key)) is not None}


def rb_save_host(root, host):
    host.mkdir(mode=0o700)
    files = []
    for name in sorted(host_names(read_json(root / STATE)['files']) | {STATE, *RUNTIME, 'docker'}):
        path = root / name
        if path.exists():
            files.append(path)
            if name == '.docker-tls':
                files.extend(sorted(path.rglob('*')))
    metadata = {}
    for path in [root, *files]:
        info = path.lstat()
        name = path.relative_to(root).as_posix()
        directory = stat.S_ISDIR(info.st_mode)
        require(directory or (stat.S_ISREG(info.st_mode) and info.st_nlink == 1),
                'Unsupported file or link in the installation controls: ' + name)
        metadata[name] = {'uid': info.st_uid, 'gid': info.st_gid, 'mode': stat.S_IMODE(info.st_mode),
                          'mtime_ns': info.st_mtime_ns, 'directory': directory}
        if directory:
            (host / name).mkdir(mode=0o700, exist_ok=True)
        else:
            target = host / name
            target.parent.mkdir(mode=0o700, exist_ok=True)
            with path.open('rb') as source, target.open('xb') as output:
                shutil.copyfileobj(source, output)
            rb_sync(target)
    for name, item in sorted(metadata.items(), reverse=True):
        if item['directory']:
            rb_sync_directory(host / name)
    return metadata


def rb_restore_host(host, stage, metadata, launcher):
    import os

    stage.mkdir(mode=0o700)
    ordered = sorted(metadata, key=lambda name: (name.count('/'), name))
    for name in ordered:
        item = metadata[name]
        if name == '.':
            continue
        target = stage / name
        if item['directory']:
            target.mkdir(mode=0o700, exist_ok=True)
        else:
            source = launcher if name == 'install.sh' else host / name
            with source.open('rb') as stream, target.open('xb') as output:
                shutil.copyfileobj(stream, output)
    state_path = stage / STATE
    state = read_json(state_path)
    state['files']['install.sh'] = digest(stage / 'install.sh')
    state_path.write_text(json.dumps(state, indent=2, sort_keys=True) + '\n')
    for name in reversed(ordered):
        item = metadata[name]
        target = stage / name
        info = target.stat()
        if (info.st_uid, info.st_gid) != (item['uid'], item['gid']):
            os.chown(target, item['uid'], item['gid'])
        target.chmod(item['mode'])
        os.utime(target, ns=(info.st_atime_ns, item['mtime_ns']))
        if item['directory']:
            rb_sync_directory(target)
        else:
            rb_sync(target)


def rb_relative(name):
    path = PurePosixPath(name)
    require(isinstance(name, str) and not path.is_absolute() and '..' not in path.parts
            and '\x00' not in name, 'Unsafe path in the rollback archive.')
    return path


def rb_volume_archive(file, name, source_version):
    import posixpath
    import tarfile

    entries = {}
    with tarfile.open(file, 'r:') as archive:
        for member in archive:
            path = rb_relative(member.name)
            require(path not in entries and (member.isdir() or member.isfile() or member.issym() or member.islnk()),
                    'Unsupported or duplicate entry in the rollback volume archive: ' + name)
            if member.issym():
                rb_relative(posixpath.normpath(str(path.parent / member.linkname)))
            elif member.islnk():
                rb_relative(member.linkname)
            entries[path] = member
        require(PurePosixPath('.') in entries and entries[PurePosixPath('.')].isdir(), 'Rollback volume archive has no root: ' + name)
        for path, member in entries.items():
            require(all(parent in entries and entries[parent].isdir() for parent in path.parents),
                    'Rollback volume archive uses an unsupported link or path: ' + name)
            if member.islnk():
                target = entries.get(rb_relative(member.linkname))
                require(target is not None and target.isfile(), 'Rollback volume archive has an invalid hard link: ' + name)
        expected = {'database': {'database.sqlite'}, 'config': {'app.key', 'core.version'}}.get(name, set())
        for file in expected:
            member = entries.get(PurePosixPath(file))
            require(member is not None and member.isfile() and member.size > 0, 'Required persistent file is missing: ' + file)
            with archive.extractfile(member) as content:
                if file == 'database.sqlite':
                    require(content.read(16) == b'SQLite format 3\x00', 'The saved database is not SQLite.')
                elif file == 'core.version':
                    require(content.read(64).decode().strip() == source_version, 'The saved database was initialized by a different version.')
                else:
                    require(re.fullmatch(rb'base64:[A-Za-z0-9+/]{43}=\s*', content.read(128)),
                            'The persistent application key is missing or invalid.')


def rb_image_archive(file, images, archive_hash):
    import tarfile

    expected = rb_saved_images(images)
    with tarfile.open(file, 'r:') as archive:
        members = {}
        for item in archive.getmembers():
            name = rb_relative(item.name).as_posix()
            require(name not in members, 'Duplicate path in the saved Docker image archive.')
            members[name] = item

        def read(name, checksum=None, size=None):
            member = members.get(name)
            require(member is not None and member.isfile() and member.size <= 8 * 1024**2
                    and (size is None or member.size == size), 'The saved Docker image metadata is missing or invalid.')
            content = archive.extractfile(member).read()
            identity = 'sha256:' + hashlib.sha256(content).hexdigest()
            require(checksum is None or checksum == identity, 'A saved Docker image metadata blob has an invalid digest.')
            return identity, json.loads(content, object_pairs_hook=unique)

        def descriptor(item):
            checksum = item['digest']
            size = item['size']
            require(RB_IMAGE.fullmatch(checksum) and type(size) is int and size > 0,
                    'The saved Docker image contains an invalid OCI descriptor.')
            return 'blobs/sha256/' + checksum[7:], checksum, size

        checked_layers = set()

        def configurations(item, ancestry):
            name, checksum, size = descriptor(item)
            require(checksum not in ancestry and len(ancestry) < 8, 'The saved Docker image index contains a cycle.')
            platform = item.get('platform', {})
            system = platform.get('os'), platform.get('architecture')
            attestations = item.get('annotations', {}).get('vnd.docker.reference.type') == 'attestation-manifest'
            auxiliary = attestations or system == ('unknown', 'unknown')
            if name not in members and (auxiliary or (all(system) and system not in selected_platforms)):
                # The local image store can have only the native variant of an otherwise complete OCI index.
                return {}
            _, value = read(name, checksum, size)
            require(value['schemaVersion'] == 2, 'The saved Docker image uses an unsupported manifest format.')
            if 'manifests' in value:
                configs = {}
                for child in value['manifests']:
                    configs.update(configurations(child, ancestry | {checksum}))
                return configs
            config_name, config_id, config_size = descriptor(value['config'])
            _, config = read(config_name, config_id, config_size)
            for layer in value['layers']:
                layer_name, layer_id, layer_size = descriptor(layer)
                member = members.get(layer_name)
                require(member is not None and member.isfile() and member.size == layer_size,
                        'A layer is missing or invalid in the saved Docker image.')
                if layer_id not in checked_layers:
                    with archive.extractfile(member) as content:
                        checksum = hashlib.sha256()
                        for block in iter(lambda: content.read(1024**2), b''):
                            checksum.update(block)
                    require('sha256:' + checksum.hexdigest() == layer_id, 'A saved Docker image layer has an invalid digest.')
                    checked_layers.add(layer_id)
            return {} if auxiliary else {config_id: config}

        _, manifest = read('manifest.json')
        require(isinstance(manifest, list) and manifest, 'The saved Docker image archive has an invalid manifest.')
        compatible = {}
        for image in manifest:
            require(not image.get('RepoTags'), 'The saved Docker image archive would replace local tags.')
            name = rb_relative(image['Config']).as_posix()
            identity, config = read(name)
            compatible[identity] = config
        selected_platforms = {(config.get('os'), config.get('architecture')) for config in compatible.values()}
        release_images = {key: images[key] for key in ('app', 'preview') if images.get(key)}
        release_configs = {key: [compatible[identity]] if identity in compatible else []
                           for key, identity in release_images.items()}
        if 'index.json' in members:
            _, index = read('index.json')
            top = index['manifests']
            indexed = {entry['digest'] for entry in top}
            require(index['schemaVersion'] == 2 and len(top) == len(indexed) == len(expected)
                    and (indexed == expected or set(compatible) == expected),
                    'The saved Docker image IDs do not match the rollback checkpoint.')
            checked = set()
            for entry in top:
                annotations = entry.get('annotations', {})
                require(all(annotations.get(key) in (None, '', entry['digest'])
                            for key in ('org.opencontainers.image.ref.name', 'io.containerd.image.name')),
                        'The saved Docker image index would replace local tags.')
                configs = configurations(entry, set())
                require(configs, 'The saved Docker image index has no runnable images.')
                checked.update(configs)
                for key, identity in release_images.items():
                    if entry['digest'] == identity:
                        release_configs[key].extend(configs.values())
            require(set(compatible) <= checked, 'The saved Docker image archive contains an unrelated image configuration.')
        require(all(configs and all(((config.get('config') or {}).get('Labels') or {}).get('org.ilogview.release.archive') == archive_hash
                                    for config in configs) for configs in release_configs.values()),
                'The saved Docker images do not match the verified release.')


def rb_volume_run(project, name, image, statements, *, output=None, source=None, readonly=False):
    mount = f'type=volume,source={project}_{name},target=/checkpoint-volume,volume-nocopy'
    if readonly:
        mount += ',readonly'
    operation = ('read' if readonly else 'restore') + ' volume ' + name
    rb_docker('run', '--rm', '-i', '--pull', 'never', '--network', 'none', '--read-only',
              '--security-opt', 'no-new-privileges', '--cap-drop', 'ALL', '--cap-add', 'DAC_OVERRIDE',
              '--cap-add', 'CHOWN', '--cap-add', 'FOWNER', '--cap-add', 'FSETID', '--user', '0:0',
              '--mount', mount, '--entrypoint', '/bin/sh', image, '-ec', statements, stdin=source, stdout=output,
              operation=operation)


def rb_save_volume(path, name, project, image):
    with path.open('xb') as output:
        rb_volume_run(project, name, image,
                      'exec tar --numeric-owner --acls --xattrs -cpf - -C /checkpoint-volume .',
                      output=output, readonly=True)
    rb_sync(path)


def rb_active(root, *, full=False):
    slot = rb_slot(root)
    if slot is None or not rb_exists(slot / 'current.json'):
        return slot, None, None
    pointer = rb_json(slot / 'current.json')
    generation = pointer['generation']
    require(set(pointer) == {'generation', 'manifest'} and RB_GENERATION.fullmatch(generation)
            and SHA.fullmatch(pointer['manifest']), 'The rollback pointer is invalid.')
    saved = slot / generation
    rb_private(saved, directory=True)
    manifest_file = saved / 'manifest.json'
    manifest = rb_json(manifest_file)
    require(digest(manifest_file) == pointer['manifest'] and manifest['schema'] == 1
            and manifest['root'] == str(root) and manifest['generation'] == generation
            and RB_PROJECT.fullmatch(manifest['project']) and version_key(manifest['source']) < version_key(manifest['target'])
            and re.fullmatch(r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z', manifest['created']),
            'The rollback checkpoint metadata is corrupt or belongs to a different directory.')
    if not full:
        return slot, saved, manifest
    host = saved / 'host'
    rb_private(host, directory=True)
    require(set(manifest['volumes']) == set(RB_VOLUMES) and all(manifest['volumes'][name] is not None for name in RB_VOLUMES[:4]),
            'The rollback checkpoint does not contain all application volumes.')
    require(set(manifest['running']) <= set(manifest['services']) <= {*RB_SERVICES, PREVIEW_SERVICE}
            and len(set(manifest['services'])) == len(manifest['services'])
            and len(set(manifest['running'])) == len(manifest['running']), 'The saved service list is invalid.')
    require({'.', *[path.relative_to(host).as_posix() for path in host.rglob('*')]} == set(manifest['host']),
            'The saved installation controls are incomplete.')
    for name, item in manifest['host'].items():
        rb_private(host / rb_relative(name), directory=item['directory'])
        require(type(item['directory']) is bool and type(item['mode']) is int and 0 <= item['mode'] <= 0o7777
                and all(type(item[key]) is int and item[key] >= 0 for key in ('uid', 'gid', 'mtime_ns')),
                'The saved filesystem metadata is invalid.')
    archive_names = {name + '.tar' for name in RB_VOLUMES if manifest['volumes'][name] is not None} | {'images.tar'}
    expected = {f'host/{name}' for name, item in manifest['host'].items() if not item['directory']} | archive_names
    require(set(manifest['files']) == expected and {path.name for path in saved.iterdir()} == archive_names | {'host', 'manifest.json'},
            'The rollback checkpoint contains unexpected files or archives.')
    for name, checksum in manifest['files'].items():
        path = saved / name
        rb_private(path)
        require(SHA.fullmatch(checksum) and digest(path) == checksum, 'Rollback file checksum mismatch: ' + name)
    state, image = rb_controls(host)
    settings = rb_settings(host)
    require(state['version'] == manifest['source'] and image == manifest['images']['app']
            and preview_image(host) == manifest['images'].get('preview')
            and settings['project'] == manifest['project'] and state['archive_sha256'] == manifest['archive_sha256'],
            'Saved release controls and rollback metadata do not match.')
    config = rb_config(host, settings)
    require(config['services']['caddy']['image'] == manifest['images']['caddy_reference']
            and all(config['services'][service]['image'] == image for service in (*RB_SERVICES[:-1], 'init')),
            'Saved Docker Compose image references do not match the rollback checkpoint.')
    require(settings['tls'] not in ('self-signed', 'letsencrypt') or manifest['images']['caddy'] is not None,
            'The HTTPS checkpoint lacks the Caddy image.')
    for name in RB_VOLUMES:
        if manifest['volumes'][name] is not None:
            rb_volume_archive(saved / (name + '.tar'), name, manifest['source'])
    rb_image_archive(saved / 'images.tar', manifest['images'], state['archive_sha256'])
    return slot, saved, manifest


def rb_clean_generations(slot, active):
    for path in slot.iterdir():
        if path.name != active and RB_GENERATION.fullmatch(path.name):
            rb_private(path, directory=True)
            shutil.rmtree(path)
    rb_sync_directory(slot)


def rb_resume_capture(root, project, ids, settings):
    import time

    expected = set(ids)
    containers = rb_containers(root, project)
    running = {item['Id'] for item in containers if rb_running(item)}
    resume = expected - running
    if not resume:
        require(running == expected, 'The running services changed during the failed capture.')
        return containers
    rb_docker('start', *sorted(resume), operation='restart services after the failed capture')
    for attempt in range(60):
        containers = rb_containers(root, project)
        running = [item for item in containers if item['State']['Running'] and not item['State']['Restarting']]
        if {item['Id'] for item in running} == expected and all(
                item['State'].get('Health', {}).get('Status', 'healthy') == 'healthy' for item in running):
            services = {rb_service(item) for item in running}
            if 'app' in services:
                managed_tls = 'caddy' in services and settings['tls'] in ('self-signed', 'letsencrypt')
                rb_wait_endpoint(settings, root, check_tls=managed_tls)
            return containers
        if attempt < 59:
            time.sleep(2)
    raise ValueError('The services restarted after the failed capture but did not become ready.')


def rb_capture(root, source, target, launcher):
    from datetime import datetime, timezone
    import tarfile
    import uuid

    require(version_key(source) < version_key(target), 'Create a rollback checkpoint only before a version increase.')
    slot, _, previous = rb_active(root)
    if slot is None:
        slot = rb_slot(root, create=True)
    pointer = slot / 'current.json'
    initial_pointer = rb_json(pointer) if rb_exists(pointer) else {}
    require(launcher.is_file() and not launcher.is_symlink() and launcher.stat().st_size <= 1024**2,
            'A recovery launcher is unavailable.')
    state, image = rb_controls(root)
    require(state['version'] == source, 'The installed release changed before capture.')
    settings = rb_settings(root)
    project = settings['project']
    daemon = rb_daemon()
    require(previous is None or (previous['project'] == project and previous['daemon'] == daemon),
            'The existing rollback checkpoint belongs to a different Docker project or daemon.')
    config = rb_config(root, settings)
    containers = rb_containers(root, project)
    require(not any(rb_oneoff(item) and rb_running(item) for item in containers),
            'An iLogView setup or maintenance container is running. Wait for it before upgrading.')
    inventory = rb_volume_inventory(project, containers)
    require(all(inventory[name] is not None for name in RB_VOLUMES[:4]), 'An application volume is missing. The update was stopped before changing any data.')
    images = rb_images(state, image, config, containers, settings, inventory)
    capture = slot / 'capture.json'
    if rb_exists(capture) and previous and rb_json(capture).get('generation') == previous['generation']:
        capture.unlink()
        rb_sync_directory(slot)
    if rb_exists(capture):
        journal = rb_json(capture)
        require(journal['source'] == source and journal['target'] == target and journal['daemon'] == daemon
                and journal['project'] == project and set(journal['running']) <= {item['Id'] for item in containers},
                'An unfinished checkpoint capture belongs to a different upgrade. Retry that upgrade first.')
        running_ids = journal['running']
    else:
        running_ids = [item['Id'] for item in containers if rb_running(item)]
    generation = 'copy-' + uuid.uuid4().hex
    saved = slot / generation
    published = False
    rb_write_json(capture, {'source': source, 'target': target, 'daemon': daemon, 'project': project,
                            'running': running_ids, 'generation': generation})
    try:
        rb_write(slot / 'install.sh', launcher.read_bytes())
        saved.mkdir(mode=0o700)
        with (saved / 'images.tar').open('xb') as output:
            rb_docker('image', 'save', *sorted(rb_saved_images(images)), stdout=output)
        rb_sync(saved / 'images.tar')
        rb_image_archive(saved / 'images.tar', images, state['archive_sha256'])
        rb_stop(containers)
        stopped = rb_containers(root, project)
        require(not any(rb_running(item) for item in stopped) and rb_volume_inventory(project, stopped) == inventory,
                'A writer or volume changed during rollback capture.')
        host = rb_save_host(root, saved / 'host')
        for name in RB_VOLUMES:
            if inventory[name] is not None:
                file = saved / (name + '.tar')
                rb_save_volume(file, name, project, image)
                rb_volume_archive(file, name, source)
        after = rb_containers(root, project)
        require(not any(rb_running(item) for item in after) and rb_volume_inventory(project, after) == inventory
                and rb_controls(root) == (state, image), 'The installation changed during rollback capture.')
        files = {path.relative_to(saved).as_posix(): digest(path) for path in saved.rglob('*') if path.is_file()}
        manifest = {'schema': 1, 'root': str(root), 'project': project, 'daemon': daemon, 'generation': generation,
                    'source': source, 'target': target, 'created': datetime.now(timezone.utc).isoformat(timespec='microseconds').replace('+00:00', 'Z'),
                    'archive_sha256': state['archive_sha256'], 'host': host, 'images': images, 'files': files,
                    'volumes': {name: inventory[name] for name in RB_VOLUMES},
                    'services': sorted(rb_service(item) for item in containers if not rb_oneoff(item)),
                    'running': sorted(rb_service(item) for item in containers if item['Id'] in running_ids)}
        rb_write_json(saved / 'manifest.json', manifest)
        rb_sync_directory(saved)
        rb_write_json(slot / 'current.json', {'generation': generation, 'manifest': digest(saved / 'manifest.json')})
        published = True
        capture.unlink(missing_ok=True)
        rb_clean_generations(slot, generation)
    except BaseException as error:
        if not published:
            current = rb_json(pointer) if rb_exists(pointer) else {}
            if current.get('generation') != generation:
                try:
                    rb_clean_generations(slot, previous['generation'] if previous else None)
                finally:
                    resumed = rb_resume_capture(root, project, running_ids, settings)
                if isinstance(error, (ValueError, OSError, tarfile.TarError)):
                    require(rb_controls(root) == (state, image) and rb_volume_inventory(project, resumed) == inventory
                            and (rb_json(pointer) if rb_exists(pointer) else {}) == initial_pointer,
                            'Installation or rollback state changed during the failed capture.')
                    capture.unlink(missing_ok=True)
                    rb_sync_directory(slot)
                    message = 'A saved rollback archive is invalid or incomplete.' if isinstance(error, tarfile.TarError) else str(error)
                    raise RollbackCaptureCancelled(message) from error
        raise


def rb_restore_ownership(root, manifest):
    require(rb_daemon() == manifest['daemon'], 'The checkpoint belongs to a different Docker daemon.')
    if rb_exists(root):
        current, image = rb_controls(root, interrupted=True)
        require(current['version'] in (manifest['source'], manifest['target'])
                and rb_settings(root)['project'] == manifest['project'],
                'The checkpoint is for a different version or Docker project.')
        possible_images = {manifest['images']['app'], image}
        possible_preview_images = {manifest['images'].get('preview'), preview_image(root)}
    else:
        possible_images = None
    containers = rb_containers(root, manifest['project'])
    require(not any(item['State'].get('Paused') for item in containers),
            'Resume the paused iLogView container before attempting rollback.')
    if possible_images is not None:
        require(all(item['Image'] in (possible_preview_images if rb_service(item) == PREVIEW_SERVICE else possible_images)
                    for item in containers if rb_service(item) != 'caddy'),
                'The Docker project has an application image outside the checkpoint and installed release.')
    inventory = rb_volume_inventory(manifest['project'], containers)
    same_volumes = 0
    for name, old in manifest['volumes'].items():
        current = inventory[name]
        if old is not None and current is not None:
            require(current == old or current['labels'].get(RB_RESTORE_LABEL) == manifest['generation'],
                    'A Docker volume has been replaced since the rollback checkpoint: ' + name)
            if name in RB_VOLUMES[:4]:
                same_volumes += 1
    require(same_volumes > 0 or bool(containers) or not any(inventory.values()),
            'No current Docker resources can identify the installation that owns these volumes.')
    return containers, inventory


def rb_restore_volume(saved, name, project, previous, current, generation, image):
    volume = f'{project}_{name}'
    if previous is None:
        if current is not None:
            rb_docker('volume', 'rm', volume)
        return
    if current is None:
        labels = previous['labels'] | {RB_RESTORE_LABEL: generation}
        command = ['volume', 'create', '--driver', 'local']
        for label, value in sorted(labels.items()):
            command.extend(['--label', f'{label}={value}'])
        rb_docker(*command, volume)
    with (saved / (name + '.tar')).open('rb') as archive:
        rb_volume_run(project, name, image, 'cd /checkpoint-volume; '
                      'find . -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +; '
                      'exec tar --numeric-owner --same-owner --same-permissions --delay-directory-restore '
                      '--acls --xattrs -xpf -', source=archive)
    with (saved / (name + '.tar')).open('rb') as archive:
        rb_volume_run(project, name, image, 'exec tar --numeric-owner --acls --xattrs -df - -C /checkpoint-volume',
                      source=archive, readonly=True)


def rb_load_images(saved, manifest):
    expected = manifest['images']
    ids = sorted(rb_saved_images(expected))
    images = rb_docker('image', 'inspect', *ids, allowed_failure=True)
    if images.returncode != 0:
        rb_docker('image', 'load', '--input', str(saved / 'images.tar'))
    inspected = {item['Id']: item for item in rb_docker_json('image', 'inspect', *ids)}
    require(set(inspected) == set(ids)
            and all((inspected[expected[key]]['Config'].get('Labels') or {}).get('org.ilogview.release.archive') == manifest['archive_sha256']
                    for key in ('app', 'preview') if expected.get(key)),
            'Docker did not load the saved iLogView images.')


def rb_wait_endpoint(settings, root, *, check_tls=True):
    import time
    from urllib.parse import urlsplit

    def check(url, arguments, error):
        for attempt in range(30):
            reply = rb_command(['curl', '--fail', '--silent', '--show-error', '--max-time', '8', '--noproxy', '*',
                                '--output', '/dev/null', *arguments, '--', url], allowed_failure=True)
            if reply.returncode == 0:
                return
            if attempt < 29:
                time.sleep(2)
        raise ValueError(error)

    app_bind = '127.0.0.1' if settings['app_bind'] == '0.0.0.0' else settings['app_bind']
    check(f'http://{app_bind}:{settings["port"]}/up', [], 'The restored iLogView application did not pass the HTTP /up check.')
    tls = settings['tls']
    if check_tls and tls in ('self-signed', 'letsencrypt'):
        bind = '127.0.0.1' if settings['bind'] == '0.0.0.0' else settings['bind']
        host = urlsplit(settings['url']).hostname
        port = settings['https_port']
        arguments = ['--connect-to', f'{host}:{port}:{bind}:{port}']
        if tls == 'self-signed':
            arguments.extend(['--cacert', str(root / '.docker-tls/root.crt')])
        check(settings['url'] + '/up', arguments, 'The restored iLogView application did not pass the TLS /up check.')


def rb_mount_boundary(*paths):
    import os

    if not Path('/proc/self/mountinfo').is_file():
        require(not any(os.path.ismount(path) for path in paths), 'A managed rollback directory is a mount point.')
        return
    with Path('/proc/self/mountinfo').open() as stream:
        for line in stream:
            encoded = line.split(' ', 5)[4]
            mount = PurePosixPath(re.sub(r'\\([0-7]{3})', lambda match: chr(int(match[1], 8)), encoded))
            require(not any(mount == path or path in mount.parents for path in paths),
                    'A managed rollback directory contains or is a mount point.')


def rb_retirement_contents(root, slot, manifest):
    records = {'location.json', 'current.json', 'install.sh', 'capture.json', 'restore-compose.yaml'}
    for path in slot.iterdir():
        if path.name in records or re.fullmatch(r'\.write-[a-z0-9_]{8}', path.name):
            rb_private(path)
        elif RB_GENERATION.fullmatch(path.name):
            rb_private(path, directory=True)
            record = rb_json(path / 'manifest.json')
            required = {'manifest.json'} | set(record['files']) | {
                (PurePosixPath('host') / name).as_posix() for name, metadata in record['host'].items() if metadata['directory']}
            actual = {item.relative_to(path).as_posix() for item in path.rglob('*')}
            require(record['root'] == str(root) and record['generation'] == path.name and actual == required,
                    'The rollback directory contains files outside its recorded checkpoint.')
            for name in actual:
                rb_private(path / name, directory=name not in record['files'] and name != 'manifest.json')
        elif re.fullmatch(r'restore-host-[a-f0-9]{32}', path.name):
            paths = tuple(path.rglob('*'))
            require(path.is_dir() and not path.is_symlink() and all(
                not item.is_symlink() and item.relative_to(path).as_posix() in manifest['host'] for item in paths),
                'The interrupted restore directory contains unexpected files.')
        elif re.fullmatch(r'replaced-host-[a-f0-9]{32}', path.name):
            rb_controls(path, interrupted=True)
        else:
            raise ValueError('The rollback directory contains an unexpected file or directory: ' + path.name)


def rb_retire(root, slot, manifest):
    import uuid

    rb_private(slot, directory=True)
    rb_mount_boundary(slot)
    rb_retirement_contents(root, slot, manifest)
    retired = root.with_name(root.name + '.rollback.retired-' + uuid.uuid4().hex)
    slot.rename(retired)
    rb_sync_directory(root.parent)
    try:
        shutil.rmtree(retired)
    except OSError:
        print('The checkpoint is no longer active. Its private files remain in ' + str(retired), file=sys.stderr)


def rb_restore(root, launcher):
    import uuid

    slot, saved, manifest = rb_active(root, full=True)
    require(manifest is not None, 'No rollback checkpoint is available for this installation.')
    rb_mount_boundary(root, slot)
    device = root.parent.stat().st_dev
    require(slot.stat().st_dev == device and (not rb_exists(root) or root.stat().st_dev == device),
            'Restore requires the installation, checkpoint and parent directory on the same filesystem.')
    rb_retirement_contents(root, slot, manifest)
    recovery = slot / 'install.sh'
    rb_private(recovery)
    require(launcher.is_file() and not launcher.is_symlink() and launcher.stat().st_size <= 1024**2,
            'A recovery launcher is unavailable.')
    containers, inventory = rb_restore_ownership(root, manifest)
    settings = rb_settings(saved / 'host')
    project = settings['project']
    image = manifest['images']['app']
    stage = slot / ('restore-host-' + uuid.uuid4().hex)
    backup = slot / ('replaced-host-' + uuid.uuid4().hex)
    rb_restore_host(saved / 'host', stage, manifest['host'], launcher)
    rb_controls(stage)
    rb_load_images(saved, manifest)
    override = None
    caddy = manifest['images']['caddy']
    if caddy is not None:
        override = slot / 'restore-compose.yaml'
        rb_write_json(override, {'services': {'caddy': {'image': caddy, 'pull_policy': 'never'}}})
    rb_stop(containers)
    stopped = rb_containers(root, project)
    require({item['Id'] for item in stopped} == {item['Id'] for item in containers}
            and not any(rb_running(item) for item in stopped) and rb_volume_inventory(project, stopped) == inventory,
            'A writer or volume changed before rollback could restore data.')
    if stopped:
        rb_docker('container', 'rm', *[item['Id'] for item in stopped])
    if inventory[PREVIEW_VOLUME]:
        require(rb_volume_inventory(project, [])[PREVIEW_VOLUME] == inventory[PREVIEW_VOLUME],
                'The preview socket volume changed during rollback.')
        rb_docker('volume', 'rm', f'{project}_{PREVIEW_VOLUME}')
    if rb_exists(root):
        rb_controls(root, interrupted=True)
        root.rename(backup)
        rb_sync_directory(root.parent)
        rb_sync_directory(slot)
    stage.rename(root)
    rb_sync_directory(root.parent)
    rb_sync_directory(slot)
    rb_controls(root)
    for name in RB_VOLUMES:
        require(not rb_containers(root, project), 'A container started while rollback was restoring data.')
        latest = rb_volume_inventory(project, [])
        require(latest[name] == inventory[name], 'A volume changed during rollback: ' + name)
        rb_restore_volume(saved, name, project, manifest['volumes'][name], latest[name], manifest['generation'], image)
    previously_running = set(manifest['running'])
    for_health = {'app'}
    if settings['tls'] in ('self-signed', 'letsencrypt'):
        for_health.add('caddy')
    services = previously_running | for_health
    if manifest['services']:
        rb_compose(root, project, 'up', '--no-start', '--no-build', '--pull', 'never', '--no-deps',
                   *sorted(set(manifest['services']) | services), override=override)
    rb_compose(root, project, 'up', '-d', '--no-build', '--pull', 'never', '--no-deps', '--wait', '--wait-timeout', '180',
               *sorted(services), override=override)
    rb_wait_endpoint(settings, root)
    renderer = manifest['images'].get('preview')
    if PREVIEW_SERVICE in previously_running:
        rb_compose(root, project, 'exec', '-T', PREVIEW_SERVICE, 'node', '/opt/ilogview-preview/serve.js', '--check', override=override)
    restored = rb_containers(root, project)
    rb_stop([item for item in restored if rb_service(item) not in previously_running])
    restored = rb_containers(root, project)
    require({rb_service(item) for item in restored if rb_running(item)} == previously_running
            and all(item['Image'] == {'caddy': caddy, PREVIEW_SERVICE: renderer}.get(rb_service(item), image)
                    for item in restored if rb_running(item)),
            'The restored Docker services do not match the checkpoint.')
    rb_retire(root, slot, manifest)
    print('Restored and verified iLogView ' + manifest['source'] + '.')


def rollback_command(command, arguments):
    import os
    import signal
    import tarfile

    def interrupt(number, frame):
        raise RuntimeError('Rollback operation interrupted. Retry using the saved recovery launcher if needed.')

    signal.signal(signal.SIGTERM, interrupt)
    signal.signal(signal.SIGHUP, interrupt)
    os.umask(0o077)
    root = Path(arguments[0])
    try:
        if command == 'rb-capture':
            rb_capture(root, arguments[1], arguments[2], Path(arguments[3]))
        elif command == 'rb-restore':
            rb_restore(root, Path(arguments[1]))
        else:
            slot, _, manifest = rb_active(root)
            if manifest is None:
                return
            if command == 'rb-drop':
                require(rb_daemon() == manifest['daemon'], 'The checkpoint belongs to a different Docker daemon.')
                rb_retire(root, slot, manifest)
            elif command == 'rb-info':
                print(manifest['source'], manifest['target'], manifest['created'])
            elif command == 'rb-details':
                print(f'Checkpoint for iLogView {manifest["source"]} before updating to {manifest["target"]}, saved {manifest["created"]} (UTC).')
            else:
                raise ValueError('Unknown rollback command.')
    except RollbackCaptureCancelled as error:
        print('Error: ' + str(error), file=sys.stderr)
        sys.exit(3)
    except tarfile.TarError as error:
        raise ValueError('A saved rollback archive is invalid or incomplete.') from error
    except KeyboardInterrupt as error:
        raise RuntimeError('Rollback operation interrupted. Retry using the saved recovery launcher if needed.') from error


def show_port(root):
    from urllib.parse import urlsplit

    with (root / '.docker.env').open() as stream:
        for line in stream:
            if line.startswith('ILOGVIEW_URL='):
                url = urlsplit(line.rstrip('\n').partition('=')[2])
                print('Web panel port:', url.port or (443 if url.scheme == 'https' else 80))
                return
    raise ValueError('Could not read the saved web panel URL.')


def macos_runtime_mode(runtime, compose):
    pair = (runtime, compose)
    if pair == ('c14b89ea0a408d0ef7306876d4194ee16fe4c3f8a1b2cc1d76adbc37c036ea2f', '755defc6ed7beea9268f2e225d4cf591e9247fe532ad7a04a5dfea8294b88f22'):
        return 'legacy'
    require(pair == ('465a5b8055f35f7a1f2039e9ce79262e13fae90a3e8706f50a191d64209d4675', '3b94a01baba019e1ba946b0c9de35221249cf1cacbe53687b187b37ba52dd7be'),
            'This release uses controls that are not supported by this macOS installer. '
            'Use a macOS installer built for this release or select a supported release.')
    return 'native'


def main():
    command, *arguments = sys.argv[1:]
    if command.startswith('rb-'):
        rollback_command(command, arguments)
    elif command == 'fetch':
        fetch(*arguments)
    elif command == 'discover':
        requested, metadata = arguments
        version, release = select_release(requested, Path(metadata))
        filename = f'ilogview-{version}.zip'
        release_asset(release, version, filename, MAX_ARCHIVE)
        release_asset(release, version, filename + '.sig', 128)
        print(version)
    elif command == 'compare':
        left, right = map(version_key, arguments)
        print('older' if left < right else 'newer' if left > right else 'same')
    elif command == 'installed':
        state = current_installation(Path(arguments[0]), Path(arguments[1]))
        if state:
            print(state['version'])
    elif command == 'installed-metadata':
        root = Path(arguments[0])
        require(root.is_dir() and not root.is_symlink(), 'Invalid installation directory.')
        state = read_json(root / STATE)
        version_key(state['version'])
        print(state['version'])
    elif command == 'image':
        image = (Path(arguments[0]) / 'docker/image-id').read_text().strip()
        require(image.startswith('sha256:') and SHA.fullmatch(image[7:]), 'Invalid Docker image ID.')
        print(image)
    elif command == 'module-services':
        module_services(Path(arguments[0]))
    elif command == 'lock':
        operation_lock(Path(arguments[0]), int(arguments[1]))
    elif command == 'journal-read':
        record = journal_load(Path(arguments[0]))
        if record:
            print(*(record[key] for key in ('phase', 'source', 'target', 'backup', 'archive')))
            print(record['previous_snapshot'])
    elif command == 'journal-write':
        journal_write(Path(arguments[0]), *arguments[1:])
    elif command == 'journal-clear':
        journal_clear(Path(arguments[0]))
    elif command == 'recover':
        root, script = map(Path, arguments)
        record = journal_load(root)
        if record:
            if record['phase'] == 'runtime':
                recover_runtime_lock(root)
            recover_activation(root, script, record)
    elif command == 'archive-hash':
        print(read_json(Path(arguments[0]))['archive_sha256'])
    elif command == 'has-preview':
        controls = read_json(Path(arguments[0]))['controls']
        print('yes' if PREVIEW_CONTROL in controls else 'no')
    elif command == 'macos-installed-runtime':
        root = Path(arguments[0])
        state, _ = rb_controls(root)
        compose = read_json(root / 'release.json')['files']['compose.yaml']
        print(macos_runtime_mode(state['files']['runtime.sh'], compose))
    elif command == 'port':
        show_port(Path(arguments[0]))
    else:
        root, controls, update = Path(arguments[0]), read_json(Path(arguments[1])), arguments[2] == 'true'
        if command == 'check':
            print(check_release(root, controls, update, Path(arguments[3])))
        elif command == 'activate':
            activate(root, controls, update, arguments[3], Path(arguments[4]), arguments[5], len(arguments) == 7)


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
rollback=false
cleanup=false
cleanup_args=()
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
if [[ "${1:-}" == cleanup ]]; then
    cleanup=true
    shift
    while (($#)); do
        (($# >= 2)) && [[ -n "$2" && "$2" != --* ]] || fail "Missing value for $1."
        case "$1" in
            --directory) destination=$2 ;;
            --scope) cleanup_args=(--scope "$2") ;;
            *) fail 'Use cleanup with only --directory and --scope.' ;;
        esac
        shift 2
    done
fi
while (($#)); do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --check) [[ "$check" == true ]] || fail 'Use --check as the only argument.'; shift ;;
        --rollback)
            [[ "$rollback" == false ]] || fail 'Specify --rollback only once.'
            rollback=true
            shift ;;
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
if [[ "$rollback" == true ]]; then
    [[ "$update" == false && -z "$requested" && "$has_url" == false && "$explicit_port" == false
        && ${#runtime_args[@]} == 0 ]] || fail 'Use --rollback with only an optional --directory.'
fi

check_host
[[ "$check" == false ]] || exit 0

work= volume= legacy_guard= python_work= python_cache_tmp=
finish() {
    local result=$?
    trap - EXIT
    [[ -z "$volume" ]] || docker volume rm "$volume" >/dev/null || true
    [[ -z "$work" ]] || rm -rf -- "$work"
    [[ -z "$python_work" ]] || rm -rf -- "$python_work"
    [[ -z "$python_cache_tmp" ]] || rm -f -- "$python_cache_tmp"
    [[ -z "$legacy_guard" ]] || rm -f -- "$legacy_guard"
    exit "$result"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
prepare_python

script_path=$(installer_python -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).resolve())' "${BASH_SOURCE[0]}")
[[ -f "$script_path" ]] || fail 'Save the macOS installer to a file, then run it with Bash.'
if [[ -z "$destination" ]]; then
    script_directory=${script_path%/*}
    if [[ "$rollback" == true && "$script_directory" == *.rollback ]]; then
        destination=${script_directory%.rollback}
    elif [[ -f "$script_directory/.ilogview-public" || -e "$script_directory.install-update" ]]; then
        destination=$script_directory
    else
        destination="$HOME/ilogview"
    fi
fi
[[ "$destination" != *$'\n'* && ! -L "$destination" ]] || fail 'Invalid installation directory.'
destination=$(installer_python - "$destination" <<'RESOLVE'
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

destination_parent=$(dirname -- "$destination")
tmp_parent=$(CDPATH= cd -P -- "${TMPDIR:-/tmp}" && pwd -P)
if [[ "$tmp_parent/" == "$destination/"* ]]; then tmp_parent=/tmp; fi
work=$(mktemp -d "${tmp_parent%/}/ilogview-install.XXXXXXXX")
mkdir -- "$work/builder"
write_helper
bootstrap=(installer_python "$work/builder/bootstrap.py")

polish_messages=false
case "${LC_ALL:-${LC_MESSAGES:-${LANG:-C}}}" in
    pl|pl[_@.-]*) polish_messages=true ;;
esac

installer_message() {
    local format=$1
    if [[ "$polish_messages" == true ]]; then format=$2; fi
    shift 2
    printf "$format" "$@"
}

interactive() { [[ -t 0 && -t 1 ]]; }

confirm() {
    local question=$1 default=$2 options answer
    if [[ "$default" == yes ]]; then
        options=$(installer_message '[Y/n]' '[T/n]')
    else
        options=$(installer_message '[y/N]' '[t/N]')
    fi
    while IFS= read -r -p "$question $options: " answer; do
        case "$answer" in
            '') [[ "$default" == yes ]]; return ;;
            [Yy]|[Yy][Ee][Ss]|[Tt]|[Tt][Aa][Kk]) return 0 ;;
            [Nn]|[Nn][Oo]|[Nn][Ii][Ee]) return 1 ;;
        esac
        installer_message 'Enter yes or no.\n' 'Wpisz „tak” lub „nie”.\n'
    done
    return 2
}

report_installation() {
    if [[ "$polish_messages" == true && "$phase" == completed && "$source" != - && "$source" != "$selected" ]]; then
        printf '\nZaktualizowano iLogView do wersji %s. Katalog instalacji: %s\n' "$selected" "$destination"
    elif [[ "$update" == true || "$rollback" == true ]]; then
        installer_message '\niLogView %s — installation directory: %s\n' '\niLogView %s — katalog instalacji: %s\n' "$selected" "$destination"
    else
        printf '\niLogView %s — installation directory: %s\n' "$selected" "$destination"
    fi
    "${bootstrap[@]}" port "$destination"
}

acquire_lock() {
    local lock="$destination.install-operation.lock"
    mkdir -p -- "$destination_parent" || fail 'Could not create the installation parent directory.'
    [[ ! -L "$lock" && ( ! -e "$lock" || -f "$lock" ) ]] || fail 'Invalid installer lock file.'
    exec 9<>"$lock" || fail 'Could not open the installer lock.'
    "${bootstrap[@]}" lock "$destination" 9 || fail 'Could not acquire the installer lock.'
    legacy_guard="$destination.install.lock"
    [[ $("${bootstrap[@]}" journal-read "$destination") == "$journal" ]] || fail 'The installer state changed. Run the command again.'
    cd -P -- "$destination_parent" || fail 'Could not enter the installation parent directory.'
}

write_phase() {
    "${bootstrap[@]}" journal-write "$destination" "$1" "$source" "$selected" "$backup_choice" "$archive_hash" "$previous_snapshot" \
        || fail 'Could not record the installer operation.'
    phase=$1
}

read_snapshot() {
    snapshot=$("${bootstrap[@]}" rb-info "$destination") || fail 'Could not read the rollback backup.'
    read -r snapshot_from snapshot_to snapshot_time <<< "$snapshot"
}

matching_snapshot() {
    [[ -n "$snapshot" && "$backup_choice" == yes && "$snapshot_from" == "$source"
        && "$snapshot_to" == "$selected" && "$snapshot" != "$previous_snapshot" ]]
}

recovery_command() {
    installer_message 'To retry rollback, run:\n  bash %q --rollback --directory %q\n' \
        'Aby ponowić przywracanie, uruchom:\n  bash %q --rollback --directory %q\n' "$destination.rollback/install.sh" "$destination"
}

restore_snapshot() {
    installer_message 'Rollback backup: iLogView %s, saved at %s.\n' \
        'Kopia zapasowa iLogView %s z %s (UTC).\n' "$snapshot_from" "$snapshot_time"
    installer_message 'Restoring will permanently discard all current data and changes made after that time.\n' \
        'Przywrócenie kopii bezpowrotnie usunie dane i zmiany wprowadzone po tej dacie.\n'
    if ! interactive; then
        installer_message 'Run rollback in a terminal to confirm the restore.\n' 'Uruchom przywracanie w terminalu, aby je potwierdzić.\n'
        return 1
    fi
    if ! confirm "$(installer_message 'Restore iLogView %s from the rollback backup?' 'Przywrócić teraz wersję %s?' "$snapshot_from")" no; then
        installer_message 'Rollback cancelled.\n' 'Anulowano przywracanie.\n'
        return 2
    fi
    if [[ -z "$legacy_guard" ]]; then acquire_lock; fi
    local confirmed_snapshot=$snapshot restore_launcher=$script_path
    read_snapshot
    [[ "$snapshot" == "$confirmed_snapshot" ]] || fail 'The rollback backup has changed. Run --rollback again.'
    "${bootstrap[@]}" rb-details "$destination" >/dev/null || return 1
    write_phase rollback
    if [[ ! -f "$restore_launcher" ]]; then restore_launcher="$destination.rollback/install.sh"; fi
    if "${bootstrap[@]}" rb-restore "$destination" "$restore_launcher"; then
        "${bootstrap[@]}" journal-clear "$destination" || return 1
        selected=$snapshot_from
        report_installation
        return 0
    fi
    recovery_command
    return 1
}

update_failed() {
    local result=$1
    if [[ "$source" != - && "$source" != "$selected" ]]; then
        installer_message 'The update to iLogView %s failed.\n' 'Aktualizacja iLogView do wersji %s nie powiodła się.\n' "$selected" >&2
        if [[ "$backup_choice" == yes ]]; then
            read_snapshot
            matching_snapshot || exit "$result"
            if restore_snapshot; then
                installer_message 'The update failed and iLogView %s was restored.\n' \
                    'Aktualizacja nie powiodła się. Przywrócono iLogView w wersji %s.\n' "$selected" >&2
            elif [[ "$phase" != rollback ]]; then
                recovery_command
            fi
        fi
    fi
    exit "$result"
}

complete_operation() {
    if [[ "$source" != - && "$source" != "$selected" && "$backup_choice" == no && -n "$previous_snapshot" ]]; then
        read_snapshot
        if [[ -n "$snapshot" ]]; then
            [[ "$snapshot" == "$previous_snapshot" ]] || fail 'The rollback backup has changed since this update began.'
            "${bootstrap[@]}" rb-drop "$destination"
        fi
    fi
    "${bootstrap[@]}" journal-clear "$destination"
    report_installation
    if [[ "$update" == true ]]; then update_installed_modules "$selected"; fi
}

macos_runtime() {
set -Eeuo pipefail
umask 077

usage() {
    cat <<'HELP'
iLogView Core — instalacja na macOS przez Docker Compose

  bash install.sh [--url ADRES] [--port PORT] [--bind IP] [--project NAZWA]
                  [--tls self-signed|letsencrypt|external] [--email EMAIL]
                  [--https-port PORT] [--http-port PORT]
                  [--no-password] [--reset-password]

  --url              Adres dostępny dla przeglądarki i iPhone'a (HTTP/HTTPS).
  --port             Port HTTP aplikacji; domyślnie 8080, przy Caddy tylko lokalny.
  --tls              HTTPS: lokalny certyfikat Caddy (domyślnie), Let's Encrypt
                     lub zewnętrzne proxy. Wybór jest zapamiętywany.
  --email            Adres e-mail konta Let's Encrypt.
  --https-port       Port HTTPS Caddy; domyślnie port z URL albo 443.
  --http-port        Port przekierowania HTTP Caddy; domyślnie 80.
  --bind             Adres IPv4 hosta; domyślnie 0.0.0.0 (sieć lokalna).
  --project          Nazwa instalacji/wolumenów; domyślnie ilogview-core.
  --no-password      Pomiń ustawienie hasła; nowe konto pozostaje niedostępne.
  --reset-password   Ustaw ponownie hasło istniejącego admina.
  --help             Pokaż pomoc.

Wymaga działającego Docker Engine i Docker Compose 2.20+.
Uruchamiaj z katalogu obsługi instalacji. Zachowuje dane.
Lokalny certyfikat wymaga zaufania do .docker-tls/root.crt na klientach.
Let's Encrypt wymaga publicznej domeny oraz dostępnych portów 80 i 443.
HELP
}
fail() { printf 'Błąd: %s\n' "$*" >&2; exit 1; }
on_error() {
    printf '\nInstalacja przerwana. Wolumeny i dane zostały zachowane.\n' >&2
    printf 'Sprawdź komunikat powyżej. Po błędzie migracji nie cofaj samych plików.\n' >&2
}
trap on_error ERR

root=$(pwd -P)
if [[ "${1:-}" == cleanup ]]; then
    fail "Ten instalator nie obsługuje polecenia cleanup."
fi
settings="$root/.docker.env"
[[ ! -L "$settings" ]] || fail "Plik .docker.env nie może być dowiązaniem."
project=ilogview-core
url=
port=8080
bind=0.0.0.0
no_password=false
reset_password=false
saved_project=
saved_url=
saved_tls=
tls=
tls_explicit=false
email=
email_explicit=false
https_port=
https_port_explicit=false
http_port=80
http_port_explicit=false

catalog_override=false
if [[ ${ILOGVIEW_CATALOG_URL+x} == x ]]; then
    catalog_url=$ILOGVIEW_CATALOG_URL
    catalog_override=true
fi

if [[ -f "$settings" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
        case "$line" in
            COMPOSE_PROJECT_NAME=*) project=${line#*=}; saved_project=$project ;;
            ILOGVIEW_URL=*) url=${line#*=}; saved_url=$url ;;
            ILOGVIEW_CATALOG_URL=*)
                if [[ "$catalog_override" == false ]]; then
                    catalog_url=${line#*=}
                    if [[ "$catalog_url" == \'*\' ]]; then
                        catalog_url=${catalog_url:1:${#catalog_url}-2}
                        catalog_url=${catalog_url//\\\'/\'}
                    fi
                fi ;;
            ILOGVIEW_PORT=*) port=${line#*=} ;;
            ILOGVIEW_BIND=*) bind=${line#*=} ;;
            ILOGVIEW_TLS_MODE=*) tls=${line#*=}; saved_tls=$tls ;;
            ILOGVIEW_TLS_EMAIL=*) email=${line#*=} ;;
            ILOGVIEW_HTTPS_PORT=*) https_port=${line#*=} ;;
            ILOGVIEW_HTTP_PORT=*) http_port=${line#*=} ;;
            ILOGVIEW_APP_BIND=*|ILOGVIEW_SECURE_COOKIE=*|'#'*|'') ;;
            *) fail "Nieznany wpis w .docker.env. Ten plik zawiera tylko ustawienia instalatora." ;;
        esac
    done < "$settings"
fi

while (($#)); do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --url|--port|--bind|--project|--tls|--email|--https-port|--http-port)
            (($# >= 2)) || fail "Brak wartości dla $1."
            case "$1" in
                --url) url=$2 ;;
                --port) port=$2 ;;
                --bind) bind=$2 ;;
                --project) project=$2 ;;
                --tls) tls=$2; tls_explicit=true ;;
                --email) email=$2; email_explicit=true ;;
                --https-port) https_port=$2; https_port_explicit=true ;;
                --http-port) http_port=$2; http_port_explicit=true ;;
            esac
            shift 2 ;;
        --no-password) no_password=true; shift ;;
        --reset-password) reset_password=true; shift ;;
        *) fail "Nieznany argument: $1. Użyj --help." ;;
    esac
done

[[ $(uname -s) == Darwin ]] || fail "Ten instalator jest przeznaczony dla macOS."
if [[ "$tls_explicit" == true ]]; then
    case "$tls" in self-signed|letsencrypt|external) ;; *) fail 'Wybierz --tls self-signed, letsencrypt lub external.' ;; esac
fi
[[ "$project" =~ ^[a-z0-9][a-z0-9_-]{0,50}$ ]] || fail "Nieprawidłowa nazwa projektu."
[[ -z "$saved_project" || "$project" == "$saved_project" ]] || fail "Zmiana nazwy istniejącej instalacji odłączyłaby jej dane. Użyj osobnego katalogu dla nowej instalacji."
[[ "$port" =~ ^[0-9]{1,5}$ ]] && ((10#$port >= 1 && 10#$port <= 65535)) || fail "Port musi mieścić się w zakresie 1–65535."
port=$((10#$port))
[[ "$bind" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || fail "Podaj adres IPv4 dla --bind."
IFS=. read -r -a octets <<< "$bind"
for octet in "${octets[@]}"; do ((10#$octet <= 255)) || fail "Nieprawidłowy adres IPv4."; done
[[ "$no_password" == false || "$reset_password" == false ]] || fail "Nie łącz --no-password z --reset-password."

if [[ -z "$url" ]]; then
    if [[ -t 0 ]]; then
        read -r -p "Adres aplikacji dostępny dla iPhone'a [http://localhost:$port]: " url
    fi
    url=${url:-http://localhost:$port}
fi
url=${url%/}
[[ "$url" =~ ^https?://([a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?|\[[a-fA-F0-9:]+\])(:[0-9]{1,5})?$ ]] || fail "Podaj pełny adres http:// lub https:// bez ścieżki, hasła i parametrów."
[[ "$url" != *:0 ]] || fail "Port adresu aplikacji nie może wynosić 0."
if [[ "$url" =~ :([0-9]+)$ ]]; then
    ((10#${BASH_REMATCH[1]} >= 1 && 10#${BASH_REMATCH[1]} <= 65535)) || fail "Nieprawidłowy port w adresie aplikacji."
fi
valid_port() { [[ "$1" =~ ^[0-9]{1,5}$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535)); }
secure=false
managed_tls=false
app_bind=$bind
host=${url#*://}
url_port=
if [[ "$host" =~ ^(\[[a-fA-F0-9:]+\]|[^:]+):([0-9]+)$ ]]; then
    host=${BASH_REMATCH[1]}
    url_port=$((10#${BASH_REMATCH[2]}))
fi
if [[ "$url" == https://* ]]; then
    secure=true
    if [[ "$tls_explicit" == false && -z "$saved_tls" && "$saved_url" == https://* ]]; then
        # Existing HTTPS installations already used an operator-managed proxy.
        tls=external
    elif [[ -z "$tls" || "$tls" == none ]]; then
        tls=self-signed
        if [[ -t 0 ]]; then
            printf '\nCertyfikat HTTPS:\n  1) Lokalny certyfikat Caddy (self-signed)\n  2) Let’s Encrypt — publiczna domena\n  3) Własne zewnętrzne proxy\n'
            read -r -p 'Wybór [1]: ' choice
            case "${choice:-1}" in 1) tls=self-signed ;; 2) tls=letsencrypt ;; 3) tls=external ;; *) fail 'Nieprawidłowy wybór certyfikatu.' ;; esac
        fi
    fi
    case "$tls" in self-signed|letsencrypt) managed_tls=true ;; external) ;; *) fail 'HTTPS wymaga --tls self-signed, letsencrypt lub external.' ;; esac
else
    [[ "$tls_explicit" == false ]] || fail '--tls wymaga adresu https://.'
    tls=none
fi
if [[ "$managed_tls" == true ]]; then
    [[ "$host" != \[* ]] || fail 'Caddy w tym instalatorze publikuje porty IPv4. Podaj adres IPv4 lub nazwę domeny; dla własnego proxy IPv6 użyj --tls external.'
    command -v curl >/dev/null || fail 'Kontrola HTTPS wymaga curl na hoście.'
    if [[ "$https_port_explicit" == false ]]; then
        # The URL is canonical, so an explicit/new URL also changes the mapped port.
        https_port=${url_port:-443}
    fi
    valid_port "$https_port" && valid_port "$http_port" || fail 'Porty Caddy muszą mieścić się w zakresie 1–65535.'
    https_port=$((10#$https_port)); http_port=$((10#$http_port))
    [[ -z "$url_port" || "$url_port" == "$https_port" ]] || fail '--https-port nie zgadza się z portem adresu URL.'
    if [[ -z "$url_port" && "$https_port" != 443 ]]; then url="https://$host:$https_port"; fi
    ((port != https_port && port != http_port && https_port != http_port)) || fail 'Port aplikacji, HTTP i HTTPS muszą być różne.'
    app_bind=127.0.0.1
    if [[ "$tls" == letsencrypt ]]; then
        [[ "$host" =~ ^[a-zA-Z0-9][a-zA-Z0-9.-]*\.[a-zA-Z]{2,}$ && ${#host} -le 253 ]] || fail 'Let’s Encrypt w tym instalatorze wymaga publicznej nazwy domeny, nie adresu IP.'
        IFS=. read -r -a labels <<< "$host"
        for label in "${labels[@]}"; do
            [[ ${#label} -le 63 && "$label" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?$ ]] || fail 'Nieprawidłowa nazwa domeny.'
        done
        lower_host=$(printf '%s' "$host" | tr '[:upper:]' '[:lower:]')
        case "$lower_host" in *.localhost|*.local|*.lan|*.internal|*.home|*.home.arpa|*.test|*.invalid|*.example) fail 'Let’s Encrypt wymaga publicznej domeny.' ;; esac
        ((https_port == 443 && http_port == 80)) || fail 'Let’s Encrypt wymaga w tej instalacji publicznych portów 80 i 443.'
        if [[ -z "$email" && -t 0 ]]; then read -r -p 'E-mail konta Let’s Encrypt: ' email; fi
        [[ "$email" =~ ^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]] || fail 'Podaj poprawny --email dla Let’s Encrypt.'
        printf 'Let’s Encrypt: DNS domeny musi wskazywać ten serwer, a porty 80 i 443 muszą być dostępne z Internetu.\n'
    fi
else
    [[ "$https_port_explicit" == false && "$http_port_explicit" == false ]] || fail 'Porty Caddy wymagają --tls self-signed lub letsencrypt.'
    https_port=443
    http_port=80
fi
if [[ "$tls" != letsencrypt ]]; then
    [[ "$email_explicit" == false ]] || fail '--email dotyczy wyłącznie Let’s Encrypt.'
    email=
fi
if [[ "$managed_tls" == true ]]; then
    [[ ! -L "$root/.docker-tls" && ! -L "$root/.docker-tls/Caddyfile" && ! -L "$root/.docker-tls/root.crt" ]] || fail 'Katalog TLS i jego pliki nie mogą być dowiązaniami.'
fi

command -v docker >/dev/null || fail "Zainstaluj Docker Desktop lub Colimę z klientem Docker."
docker info >/dev/null 2>&1 || fail "Brak dostępu do działającego Dockera. Uruchom Docker Desktop lub Colimę."
compose_version=$(docker compose version --short 2>/dev/null) || fail "Zainstaluj plugin Docker Compose 2.20+."
compose_version=${compose_version#v}
IFS=. read -r major minor rest <<< "$compose_version"
[[ "$major" =~ ^[0-9]+$ && "$minor" =~ ^[0-9]+$ ]] || fail "Nie można rozpoznać wersji Docker Compose."
((major > 2 || (major == 2 && minor >= 20))) || fail "Wymagany Docker Compose 2.20+."
container_image=
required_files=(compose.yaml)
if [[ -f "$root/docker/image-id" && ! -L "$root/docker/image-id" ]]; then
    container_image=$(cat "$root/docker/image-id")
    [[ "$container_image" =~ ^sha256:[a-f0-9]{64}$ ]] || fail 'Nieprawidłowy identyfikator obrazu iLogView.'
    [[ $(docker image inspect --format '{{.Id}}' "$container_image") == "$container_image" ]] || fail 'Brak obrazu iLogView. Uruchom ponownie pobrany instalator iLogView.'
    required_files+=(release.json release.sig)
elif [[ -f "$root/docker/packaged-runtime" && ! -L "$root/docker/packaged-runtime" ]]; then
    [[ $(cat "$root/docker/packaged-runtime") == 1 ]] || fail 'Nieznany format gotowej paczki Docker.'
    required_files+=(Dockerfile artisan composer.lock docker/entrypoint.sh release.json release.sig vendor/autoload.php public/build/manifest.json)
else
    required_files+=(Dockerfile artisan composer.lock docker/entrypoint.sh package-lock.json)
fi
for file in "${required_files[@]}"; do
    [[ -f "$root/$file" ]] || fail "Brak $file. Rozpakuj pełną paczkę Core."
done

# Refuse to replace another checkout's installation with the same project name.
containers=$(docker ps -aq --filter "label=com.docker.compose.project=$project")
if [[ -z "$saved_project" ]]; then
    existing_volumes=$(docker volume ls -q --filter "label=com.docker.compose.project=$project")
    [[ -z "$existing_volumes" ]] || fail "Istnieją już dane projektu $project. Użyj dotychczasowego katalogu i .docker.env albo wybierz nową nazwę projektu."
fi
for container in $containers; do
    owner=$(docker inspect --format '{{ index .Config.Labels "com.docker.compose.project.working_dir" }}' "$container")
    [[ "$owner" == "$root" ]] || fail "Projekt $project jest już uruchamiany z innego katalogu. Użyj jego katalogu lub wybierz nową nazwę --project."
done
lock="$root/.docker-install.lock"
mkdir -- "$lock" 2>/dev/null || fail "Inny instalator działa albo pozostała blokada .docker-install.lock. Sprawdź proces przed usunięciem blokady."
tmp= caddy_tmp= ca_tmp=
finish() {
    local result=$? temporary
    trap - EXIT
    for temporary in "$tmp" "$caddy_tmp" "$ca_tmp"; do
        if [[ -n "$temporary" ]]; then rm -f -- "$temporary"; fi
    done
    rmdir -- "$lock" 2>/dev/null || true
    exit "$result"
}
trap finish EXIT

export COMPOSE_PROJECT_NAME="$project" ILOGVIEW_URL="$url" ILOGVIEW_PORT="$port" ILOGVIEW_BIND="$bind" ILOGVIEW_SECURE_COOKIE="$secure"
export ILOGVIEW_APP_BIND="$app_bind" ILOGVIEW_TLS_MODE="$tls" ILOGVIEW_TLS_EMAIL="$email" ILOGVIEW_HTTPS_PORT="$https_port" ILOGVIEW_HTTP_PORT="$http_port"
if [[ ${catalog_url+x} == x ]]; then
    if [[ -n "$catalog_url" && ( "$catalog_url" != https://?* || "$catalog_url" == *[[:space:][:cntrl:]]*
            || "$catalog_url" == *\\* ) ]]; then
        fail "ILOGVIEW_CATALOG_URL musi być adresem HTTPS albo pustą wartością."
    fi
    export ILOGVIEW_CATALOG_URL="$catalog_url"
fi
tmp=$(mktemp "$root/.docker.env.XXXXXX")
printf 'COMPOSE_PROJECT_NAME=%s\nILOGVIEW_URL=%s\nILOGVIEW_PORT=%s\nILOGVIEW_BIND=%s\nILOGVIEW_SECURE_COOKIE=%s\nILOGVIEW_APP_BIND=%s\nILOGVIEW_TLS_MODE=%s\nILOGVIEW_TLS_EMAIL=%s\nILOGVIEW_HTTPS_PORT=%s\nILOGVIEW_HTTP_PORT=%s\n' "$project" "$url" "$port" "$bind" "$secure" "$app_bind" "$tls" "$email" "$https_port" "$http_port" > "$tmp"
if [[ ${catalog_url+x} == x ]]; then
    catalog_quote_escape="\\'"
    printf "ILOGVIEW_CATALOG_URL='%s'\n" "${catalog_url//\'/$catalog_quote_escape}" >> "$tmp"
fi
mv -- "$tmp" "$settings"
compose=(docker compose --project-directory "$root" --env-file "$settings" -f "$root/compose.yaml" -p "$project")
tls_compose=("${compose[@]}" --profile tls)
"${compose[@]}" config --quiet
if [[ "$managed_tls" == true ]]; then
    mkdir -p -- "$root/.docker-tls"
    chmod 0700 "$root/.docker-tls"
    caddy_tmp=$(mktemp "$root/.docker-tls/Caddyfile.XXXXXX")
    {
        printf '{\n    admin off\n    auto_https disable_redirects\n    skip_install_trust\n'
        if [[ "$tls" == self-signed && "$host" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
            # IP clients omit SNI; Docker's internal address differs from the URL.
            printf '    default_sni %s\n' "$host"
        fi
        printf '}\n\n'
        printf 'https://%s:443 {\n' "$host"
        if [[ "$tls" == self-signed ]]; then
            printf '    tls internal\n'
        else
            printf '    tls {\n        issuer acme {\n            dir https://acme-v02.api.letsencrypt.org/directory\n            email %s\n        }\n    }\n' "$email"
        fi
        printf '    reverse_proxy app:80\n}\n\n'
        printf 'http://%s:80 {\n    redir %s{uri} permanent\n}\n' "$host" "$url"
    } > "$caddy_tmp"
    chmod 0644 "$caddy_tmp"
    mv -- "$caddy_tmp" "$root/.docker-tls/Caddyfile"
    "${tls_compose[@]}" run --rm --no-deps caddy caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
fi
if [[ -z "$container_image" ]]; then
    printf 'Budowanie iLogView Core (%s)...\n' "$project"
    "${compose[@]}" build app
else
    printf 'Uruchamianie obrazu iLogView (%s)...\n' "$project"
fi

printf 'Przygotowanie trwałych danych i migracji...\n'
"${tls_compose[@]}" stop caddy app modules queue reverb live
"${compose[@]}" run --rm --no-deps init

if [[ "$no_password" == false ]]; then
    configured=0
    "${compose[@]}" run --rm --no-deps -T --user 33:33 app admin-configured || configured=$?
    [[ "$configured" == 0 || "$configured" == 3 ]] || fail "Nie można odczytać stanu konta administratora."
    if [[ "$configured" == 3 || "$reset_password" == true ]]; then
        [[ -t 0 && -t 1 ]] || fail "Ustawienie hasła wymaga terminala. Uruchom interaktywnie lub użyj --no-password i później ustaw hasło przez CLI."
        "${compose[@]}" run --rm --no-deps --user 33:33 app bash -c 'stty -echo && exec php artisan ilogview:admin:password'
    fi
fi

"${compose[@]}" up -d --no-build --wait --wait-timeout 180 app modules queue reverb live
if [[ "$managed_tls" == true ]]; then
    # Recreate when Caddyfile changed; container restarts retain the CA/ACME volumes.
    "${tls_compose[@]}" up -d --no-build --force-recreate --wait --wait-timeout 120 caddy
    curl_options=(--fail --silent --show-error --max-time 8 --noproxy '*')
    if [[ "$tls" == self-signed ]]; then
        ca_tmp=$(mktemp "$root/.docker-tls/root.crt.XXXXXX")
        ca_ready=false
        for ((attempt=0; attempt<30; attempt++)); do
            if "${tls_compose[@]}" exec -T caddy cat /data/caddy/pki/authorities/local/root.crt > "$ca_tmp" 2>/dev/null && [[ -s "$ca_tmp" ]]; then ca_ready=true; break; fi
            sleep 2
        done
        [[ "$ca_ready" == true ]] || { rm -f -- "$ca_tmp"; fail 'Caddy nie utworzył lokalnego CA. Sprawdź logi kontenera caddy.'; }
        chmod 0644 "$ca_tmp"
        mv -- "$ca_tmp" "$root/.docker-tls/root.crt"
        curl_options+=(--cacert "$root/.docker-tls/root.crt")
    fi
    check_ip=$bind
    [[ "$check_ip" != 0.0.0.0 ]] || check_ip=127.0.0.1
    curl_options+=(--connect-to "$host:$https_port:$check_ip:$https_port")
    tls_ready=false
    for ((attempt=0; attempt<30; attempt++)); do
        if curl "${curl_options[@]}" --output /dev/null "$url/up" 2>/dev/null; then tls_ready=true; break; fi
        sleep 2
    done
    if [[ "$tls_ready" != true ]]; then
        curl "${curl_options[@]}" --output /dev/null "$url/up" || true
        fail 'HTTPS nie przeszedł weryfikacji certyfikatu i aplikacji. Dane zachowano. Sprawdź logi caddy, DNS i dostępność portów; następnie ponów instalację.'
    fi
elif [[ "$saved_tls" == self-signed || "$saved_tls" == letsencrypt ]]; then
    "${tls_compose[@]}" rm -f caddy
fi
printf '\niLogView Core działa: %s/login\nLogin: admin\n' "$url"
printf 'Ustawienia instalacji: %s\n' "$settings"
if [[ "$tls" == self-signed ]]; then
    printf 'Certyfikat lokalnego CA: %s/.docker-tls/root.crt\n' "$root"
    printf 'Zainstaluj ten certyfikat jako zaufany na komputerze i iPhonie. Na iOS włącz pełne zaufanie w ustawieniach certyfikatów. Nie wyłączaj weryfikacji TLS.\n'
elif [[ "$tls" == letsencrypt ]]; then
    printf 'Caddy uzyskał certyfikat Let’s Encrypt i będzie go automatycznie odnawiać.\n'
elif [[ "$tls" == external ]]; then
    printf 'HTTPS obsługuje Twoje zewnętrzne proxy; instalator sprawdził tylko aplikację HTTP.\n'
fi
if [[ "$no_password" == true ]]; then
    printf 'Hasło nie zostało zmienione. Nowy panel jest niedostępny do czasu ustawienia hasła:\n'
    printf '  bash install.sh --reset-password\n'
fi
if [[ "$url" == *://localhost* || "$url" == *://127.0.0.1* ]]; then
    printf 'Do parowania iPhone’a ustaw --url na adres serwera osiągalny z telefonu.\n'
fi
}

run_runtime() {
    local runtime_mode
    runtime_mode=$("${bootstrap[@]}" macos-installed-runtime "$destination") || update_failed "$?"
    write_phase runtime
    cd -P -- "$destination"
    local result=0
    if [[ "$runtime_mode" == legacy ]]; then
        /bin/bash -c "$(declare -f macos_runtime)"$'\n''macos_runtime "$@"' \
            macos-runtime ${runtime_args[@]+"${runtime_args[@]}"} || result=$?
    else
        /bin/bash ./runtime.sh ${runtime_args[@]+"${runtime_args[@]}"} || result=$?
    fi
    cd -P -- "$destination_parent"
    if ((result != 0)); then update_failed "$result"; fi
    write_phase completed
    complete_operation
}

app_state() {
    local project_id container
    [[ -f "$destination/.docker.env" ]] || return 0
    project_id=$(sed -n 's/^COMPOSE_PROJECT_NAME=//p' "$destination/.docker.env")
    [[ "$project_id" =~ ^[a-z0-9][a-z0-9_-]{0,50}$ ]] || return 0
    container=$(docker ps -aq --filter "label=com.docker.compose.project=$project_id" \
        --filter "label=com.docker.compose.project.working_dir=$destination" \
        --filter 'label=com.docker.compose.service=app')
    if [[ "$container" =~ ^[a-f0-9]{12,64}$ ]]; then
        docker inspect --format '{{.Image}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$container"
    fi
}

module_step() {
    local container=$1
    shift
    docker exec -i --user 33:33 --workdir /var/www/html "$container" ilogview-entrypoint \
        php -d display_errors=0 -d log_errors=0 -- "$@" 2>/dev/null <<'PHP'
<?php
use App\Data\DataContext;
use App\Data\DataDB;
use App\Data\DataScopeBusy;
use App\Modules\ModuleCatalog;
use App\Modules\ModuleError;
use App\Modules\ModuleInstallLock;
use App\Modules\ModuleOperations;
use App\Modules\ModuleRegistry;
use App\Modules\ModuleRuntime;
use App\Modules\VersionConstraint;
use ILogViewModule\Dashboards\BootstrapSignature;

function safeModuleError(mixed $key): string
{
    return is_string($key) && preg_match('/\Acore\.modules\.[a-z_]+\z/', $key) ? $key : 'core.modules.error_operation_failed';
}

try {
    require 'vendor/autoload.php';
    $application = require 'bootstrap/app.php';
    $application->make(Illuminate\Contracts\Console\Kernel::class)->bootstrap();
    [, $version, $command] = $argv;
    if (config('ilogview.edition') !== 'core' || config('ilogview.version') !== $version
        || trim((string) @file_get_contents('/var/lib/ilogview/config/core.version')) !== $version) {
        echo "The running application and its database must match the installed Core release.\n";
        exit(1);
    }
    $result = app(ModuleInstallLock::class)->shared(function () use ($argv, $command, $version) {
        $installed = app(ModuleRegistry::class)->all();
        if (!app(ModuleRuntime::class)->matches($installed)) {
            return ['wait'];
        }
        $operations = app(ModuleOperations::class);
        if ($command === 'status') {
            [, , , $module, $target, $id] = $argv;
            $audit = json_decode((string) file_get_contents($operations->root().'/'.$id.'.json'), true, 32, JSON_THROW_ON_ERROR);
            if (in_array($audit['state'] ?? '', ['pending', 'running'], true)) {
                return ['wait'];
            }
            if (($audit['id'] ?? null) !== $id || ($audit['state'] ?? null) !== 'succeeded' || ($audit['module_id'] ?? null) !== $module
                || ($audit['trusted'] ?? true) || empty($audit['signature']) || !is_file($audit['backup'] ?? '')) {
                return ['rejected', $module, $target, safeModuleError($audit['error_key'] ?? null)];
            }
            $state = DataDB::table('module_states')->where('module_id', $module)->first();
            if (($installed[$module]['version'] ?? null) !== $target || ($state->prepared_version ?? null) !== $target) {
                return ['rejected', $module, $target, 'core.modules.error_preparation_pending'];
            }

            return ['updated', $module, $target];
        }
        if (app()->isDownForMaintenance() || app(DataContext::class)->suspension() !== null) {
            return ['blocked'];
        }
        if ($command === 'key') {
            if (!isset($installed['dashboards']) || !is_callable([BootstrapSignature::class, 'publicKey'])) {
                return ['done'];
            }
            try {
                $key = BootstrapSignature::publicKey();
            } catch (Throwable) {
                return ['key-failed'];
            }

            return is_string($key) && preg_match('/\A[A-Za-z0-9+\/]{43}=\z/', $key) ? ['key', $key] : ['key-failed'];
        }
        $installed = array_diff_key($installed, array_fill_keys(array_slice($argv, 3), true));
        if ($installed === []) {
            return ['done'];
        }
        $catalog = app(ModuleCatalog::class);
        $updates = [];
        foreach ($catalog->all() as $candidate) {
            $id = $candidate['id'];
            $current = $updates[$id]['version'] ?? $installed[$id]['version'] ?? null;
            if ($current !== null && version_compare($candidate['version'], $current, '>')
                && VersionConstraint::matches($version, $candidate['core'] ?? '*')
                && VersionConstraint::matches(PHP_VERSION, $candidate['php'] ?? '*')) {
                $updates[$id] = $candidate;
            }
        }
        if ($updates === []) {
            return ['done'];
        }
        ksort($updates);
        $candidate = reset($updates);
        $id = $candidate['id'];
        $target = $candidate['version'];
        foreach ($operations->all() as $audit) {
            if (in_array($audit['state'], ['pending', 'running'], true) && !$audit['trusted']
                && $audit['sha256'] === $candidate['sha256'] && $audit['signature'] === $candidate['signature']) {
                return ['queued', $id, $target, $audit['id']];
            }
        }
        try {
            return ['queued', $id, $target, $catalog->install($id, $target)];
        } catch (ModuleError $error) {
            return ['rejected', $id, $target, safeModuleError($error->messageKey)];
        } catch (Throwable) {
            return ['rejected', $id, $target, 'core.modules.error_operation_failed'];
        }
    });
    echo implode(' ', $result), PHP_EOL;
} catch (DataScopeBusy) {
    echo "wait\n";
} catch (ModuleError $error) {
    echo 'Could not verify the signed module catalog ('.safeModuleError($error->messageKey).").\n";
    exit(1);
} catch (Throwable) {
    echo "Could not read the installation or its signed HTTPS module catalog.\n";
    exit(1);
}
PHP
}

wait_module_step() {
    local deadline=$((SECONDS + 600)) output
    while ((SECONDS < deadline)); do
        output=$(module_step "$@") || fail "${output:-Could not reach the running module platform.}"
        if [[ "$output" != wait ]]; then
            printf '%s\n' "$output"
            return 0
        fi
        sleep 3
    done
    fail 'Timed out waiting for the module worker. See Modules for the operation status and retry the update.'
}

timestamp_ns() {
    installer_python - "$1" <<'TIMESTAMP'
from datetime import datetime, timezone
import re
import sys

match = re.fullmatch(r'(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})(?:\.(\d{1,9}))? ?(Z|[+-]\d{2}:?\d{2})', sys.argv[1])
if match is None:
    sys.exit('Error: Invalid Docker or filesystem timestamp.')
day, clock, fraction, offset = match.groups()
if offset == 'Z':
    offset = '+00:00'
elif len(offset) == 5:
    offset = offset[:3] + ':' + offset[3:]
stamp = datetime.fromisoformat(day + 'T' + clock + offset)
delta = stamp - datetime(1970, 1, 1, tzinfo=timezone.utc)
print((delta.days * 86400 + delta.seconds) * 10**9 + int((fraction or '').ljust(9, '0')))
TIMESTAMP
}

refresh_module_consumers() {
    local container stamp installed start container_pid restarted=0 failed=0 readiness_deadline
    local restarts=()
    stamp=$(docker exec "$module_app" sh -ec 'if test -f /var/lib/ilogview/modules/installed.json; then stat -c %y /var/lib/ilogview/modules/installed.json; fi')
    [[ -n "$stamp" ]] || return 0
    installed=$(timestamp_ns "$stamp")
    for container in "$module_reverb" "$module_live"; do
        stamp=$(docker inspect --format '{{.State.StartedAt}}' "$container")
        start=$(timestamp_ns "$stamp")
        if ((start <= installed)); then
            docker restart "$container" >/dev/null 2>&1 &
            restarts+=("$!")
            restarted=1
        fi
    done
    if ((restarted == 0)); then return 0; fi
    installer_message 'Reloading the module registry in Reverb and Live.\n' 'Ponowne wczytywanie rejestru modułów w Reverb i Live.\n'
    for container_pid in "${restarts[@]}"; do
        wait "$container_pid" || failed=1
    done
    ((failed == 0)) || fail 'Could not restart all stale live services. Check Docker and run the update again.'
    readiness_deadline=$((SECONDS + 30))
    while ((SECONDS < readiness_deadline)); do
        if docker top "$module_live" -eo pid,args 2>/dev/null | grep -F 'php artisan ilogview:live:work' >/dev/null \
            && docker exec "$module_app" php -r 'exit(@fsockopen("reverb", 8085, $code, $error, 2) === false ? 1 : 0);' >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
    done
    fail 'Reverb or Live did not become ready. Check Docker and run the update again.'
}

update_installed_modules() {
    local version=$1 services module_app module_reverb module_live reply state module target detail failures=0 changes=0
    local handled=()
    if [[ $("${bootstrap[@]}" compare "$version" 0.1.0-beta.26) == older ]]; then return 0; fi
    services=$("${bootstrap[@]}" module-services "$destination") || fail 'Could not verify the running services for module updates.'
    read -r module_app module_reverb module_live <<< "$services"
    while :; do
        if ! reply=$(wait_module_step "$module_app" "$version" next ${handled[@]+"${handled[@]}"}); then
            failures=1
            break
        fi
        read -r state module target detail <<< "$reply"
        case "$state" in
            done) break ;;
            blocked)
                printf '%s\n' 'Finish maintenance or data restoration before updating modules.' >&2
                failures=1
                break
                ;;
            queued)
                [[ "$detail" =~ ^[a-f0-9]{32}$ ]] || fail 'The module installer returned an invalid operation ID.'
                installer_message 'Updating %s to %s (operation %s).\n' 'Aktualizacja %s do %s (operacja %s).\n' "$module" "$target" "$detail"
                if ! reply=$(wait_module_step "$module_app" "$version" status "$module" "$target" "$detail"); then
                    failures=1
                    break
                fi
                read -r state module target detail <<< "$reply"
                ;;
        esac
        case "$state" in
            updated)
                installer_message 'Updated %s to %s.\n' 'Zaktualizowano %s do %s.\n' "$module" "$target"
                changes=1
                ;;
            rejected)
                installer_message 'Module %s %s failed (%s). See Modules for details.\n' 'Aktualizacja modułu %s %s nie powiodła się (%s). Szczegóły są w panelu Moduły.\n' "$module" "$target" "$detail" >&2
                failures=1
                ;;
            *) fail 'Unexpected response from the module platform.' ;;
        esac
        handled+=("$module")
    done
    refresh_module_consumers
    ((failures == 0)) || fail 'One or more module updates failed. See Modules and retry after correcting the error.'
    if ((changes == 0)); then
        installer_message 'No newer compatible versions of installed modules are available.\n' 'Brak nowszych zgodnych wersji zainstalowanych modułów.\n'
    fi
    reply=$(wait_module_step "$module_app" "$version" key) || return 1
    read -r state detail <<< "$reply"
    case "$state" in
        key) installer_message 'Dashboard pairing public key: %s\n' 'Klucz publiczny parowania Dashboardów: %s\n' "$detail" ;;
        done) ;;
        key-failed) fail 'Could not prepare the Dashboard pairing key. Check storage permissions and the existing key.' ;;
        blocked) fail 'Finish maintenance or data restoration before preparing the Dashboard pairing key.' ;;
        *) fail 'Unexpected response from the module platform.' ;;
    esac
}

prepare_runtime_args() {
    if [[ ! -f "$destination/.docker.env" ]]; then
        interactive || fail 'Run the first install in a terminal to set the admin password.'
        runtime_args+=(--project "$project")
        if [[ "$has_url" == false ]]; then
            local address=$bind interface default_url prompt
            if [[ "$address" == 0.0.0.0 ]]; then
                interface=$(LC_ALL=C route -n get -inet default 2>/dev/null | awk '$1 == "interface:" {print $2; exit}' || true)
                address=
                if [[ -n "$interface" ]]; then
                    address=$(ipconfig getifaddr "$interface" 2>/dev/null) || address=
                fi
            fi
            default_url=
            prompt='Enter the iLogView URL your iPhone can reach: '
            if [[ -n "$address" && "$address" != 127.* ]]; then
                default_url="http://$address:$port"
                prompt="Enter the iLogView URL your iPhone can reach [$default_url]: "
            else
                printf 'No LAN IPv4 address is available to suggest. Enter the full URL or use --url.\n' >&2
            fi
            read -r -p "$prompt" url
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
}

journal=$("${bootstrap[@]}" journal-read "$destination")
phase= source= selected= backup_choice=no archive_hash= previous_snapshot=
if [[ -n "$journal" ]]; then
    read -r phase source selected backup_choice archive_hash <<< "${journal%%$'\n'*}"
    if [[ "$journal" == *$'\n'* ]]; then previous_snapshot=${journal#*$'\n'}; fi
fi
if [[ "$cleanup" == true ]]; then
    [[ -z "$phase" ]] || fail 'Finish the pending installation operation before cleanup.'
    acquire_lock
    [[ -z $("${bootstrap[@]}" journal-read "$destination") ]] || fail 'An installation operation is pending.'
    managed=$("${bootstrap[@]}" installed "$destination" "$script_path")
    [[ -n "$managed" ]] || fail 'No managed iLogView installation was found.'
    bash "$destination/docker/cleanup.sh" ${cleanup_args[@]+"${cleanup_args[@]}"}
    exit 0
fi

if [[ "$rollback" == true ]]; then
    read_snapshot
    if [[ "$phase" == rollback && -z "$snapshot" ]]; then
        [[ $("${bootstrap[@]}" installed "$destination" "$script_path") == "$source" ]] || fail 'The rollback backup is missing.'
        interactive || fail 'Run rollback in a terminal.'
        acquire_lock
        "${bootstrap[@]}" journal-clear "$destination"
        selected=$source
        report_installation
        exit 0
    fi
    [[ -n "$snapshot" ]] || fail "$(installer_message 'No rollback backup is available for this installation.' 'Brak kopii zapasowej dla tej instalacji.')"
    if [[ -n "$phase" ]]; then
        matching_snapshot || fail 'No rollback backup matches the pending operation.'
    else
        if [[ -e "$destination" ]]; then
            [[ $("${bootstrap[@]}" installed-metadata "$destination") == "$snapshot_to" ]] || fail 'The rollback backup does not match the installed release.'
        elif [[ "$script_path" != "$destination.rollback/install.sh" ]]; then
            recovery_command
            fail 'The installation directory is missing. Use the launcher saved with the rollback backup.'
        fi
        source=$snapshot_from selected=$snapshot_to backup_choice=yes archive_hash=-
    fi
    result=0
    restore_snapshot || result=$?
    if ((result == 2)); then exit 0; fi
    exit "$result"
fi

if [[ "$phase" == rollback ]]; then
    recovery_command
    fail 'A rollback is in progress.'
fi

if [[ -n "$phase" ]]; then
    [[ -z "$requested" || "$requested" == "$selected" ]] || fail "An interrupted operation targets iLogView $selected. Resume that version first."
    if [[ "$source" != - && "$source" != "$selected" ]]; then
        [[ "$update" == true ]] || fail "An update to iLogView $selected is pending. Run --update to resume it."
        installer_message 'Pending iLogView update: %s to %s.\n' 'Aktualizacja iLogView z %s do %s czeka na dokończenie.\n' "$source" "$selected"
        if ! interactive; then
            installer_message 'Run --update in a terminal to resume.\n' 'Uruchom --update w terminalu, aby wznowić aktualizację.\n'
            exit 0
        fi
    fi
    acquire_lock
    "${bootstrap[@]}" recover "$destination" "$script_path"
    installed=$("${bootstrap[@]}" installed "$destination" "$script_path")
    [[ "${installed:--}" == "$source" || "$installed" == "$selected" ]] || fail 'The installation does not match the pending operation.'
    if [[ "$phase" == completed || "$phase" == runtime || ( "$phase" == ready && "$installed" == "$selected" && "$source" != "$selected" ) ]]; then
        [[ "$installed" == "$selected" ]] || fail 'The pending release is missing.'
        if [[ "$phase" == completed ]]; then
            complete_operation
        else
            if [[ "$backup_choice" == yes ]]; then
                read_snapshot
                matching_snapshot || fail 'The pending rollback backup is missing or has changed.'
            fi
            prepare_runtime_args
            run_runtime
        fi
        exit 0
    fi
    requested=$selected
else
    installed=$("${bootstrap[@]}" installed "$destination" "$script_path")
    source=${installed:--}
    if [[ "$update" == true ]]; then
        [[ -n "$installed" ]] || fail 'No iLogView installation was found in the selected directory. For a fresh install, omit --update.'
        if [[ -n "$requested" && $("${bootstrap[@]}" compare "$requested" "$installed") == older ]]; then
            fail 'Downgrading could damage application data. Use --rollback to restore a matching backup.'
        fi
        selected=$("${bootstrap[@]}" discover "$requested" "$work/release-discovery.json")
        installer_message 'Installed iLogView version: %s\nPublished iLogView version: %s\n' \
            'Zainstalowana wersja iLogView: %s\nOpublikowana wersja iLogView: %s\n' "$installed" "$selected"
        comparison=$("${bootstrap[@]}" compare "$selected" "$installed")
        if [[ "$comparison" == older ]]; then
            if [[ -n "$requested" ]]; then fail 'Downgrading could damage application data.'; fi
            installer_message 'No newer release is available.\n' 'Brak nowszej wersji.\n'
            exit 0
        fi
        if [[ "$comparison" == newer ]]; then
            installer_message 'An update to iLogView %s is available.\n' 'Dostępna jest aktualizacja iLogView do wersji %s.\n' "$selected"
            if ! interactive; then
                installer_message 'Run --update in a terminal to apply the update.\n' 'Uruchom --update w terminalu, aby przeprowadzić aktualizację.\n'
                exit 0
            fi
            if ! confirm "$(installer_message 'Update iLogView from %s to %s?' 'Zaktualizować z %s do %s?' "$installed" "$selected")" no; then
                installer_message 'Update cancelled.\n' 'Anulowano aktualizację.\n'
                exit 0
            fi
            read_snapshot
            previous_snapshot=$snapshot
            if [[ -n "$snapshot" ]]; then
                installer_message 'If you skip the new backup, the existing copy of iLogView %s will be deleted after the update to %s succeeds. You will have no backup to return to %s.\n' \
                    'Masz kopię wersji %s. Jeśli wybierzesz «nie», po udanej aktualizacji do %s usuniemy tę kopię. Powrót do wersji %s nie będzie możliwy.\n' \
                    "$snapshot_from" "$selected" "$installed"
            fi
            answer=0
            confirm "$(installer_message 'Create a rollback backup of %s?' 'Utworzyć kopię umożliwiającą powrót do %s?' "$installed")" yes || answer=$?
            case "$answer" in
                0) backup_choice=yes ;;
                2) installer_message 'Update cancelled.\n' 'Anulowano aktualizację.\n'; exit 0 ;;
            esac
        elif [[ "$has_url" == false && "$explicit_port" == false && ${#runtime_args[@]} == 0
            && ${ILOGVIEW_CATALOG_URL+x} != x && ${ILOGVIEW_SIGNING_KEYS+x} != x && -f "$destination/.docker.env" ]]; then
            app=$(app_state)
            read -r live_image live_status live_health <<< "$app"
            saved_image=$("${bootstrap[@]}" image "$destination")
            if [[ "$live_image" == "$saved_image" && "$live_status" == running && "$live_health" == healthy ]]; then
                installer_message 'No newer release is available.\n' 'Brak nowszej wersji.\n'
                acquire_lock
                [[ $("${bootstrap[@]}" installed "$destination" "$script_path") == "$installed" ]] || fail 'The installed release changed. Run the command again.'
                update_installed_modules "$installed"
                exit 0
            fi
            if [[ ( "$live_image" == "$saved_image" || "$live_status" != running ) \
                && ( "$requested" != "$installed" || "$live_status" == exited || ! -t 0 || ! -t 1 ) ]]; then
                installer_message 'No newer release is available. The managed app is not running its healthy release.\n' \
                    'Brak nowszej wersji. Aplikacja nie działa prawidłowo.\n'
                installer_message 'To repair the current installation, run:\n  bash %q --directory %q\n' \
                    'Aby naprawić instalację, uruchom:\n  bash %q --directory %q\n' "$script_path" "$destination"
                exit 0
            fi
            installer_message 'Finishing the interrupted installation of iLogView %s.\n' \
                'Dokańczanie przerwanej instalacji iLogView %s.\n' "$installed"
        fi
        requested=$selected
    elif [[ -n "$installed" && -z "$requested" ]]; then
        requested=$installed
    fi
    if [[ ! -f "$destination/.docker.env" ]] && ! interactive; then
        fail 'Run the first install in a terminal to set the admin password.'
    fi
    acquire_lock
    [[ $("${bootstrap[@]}" installed "$destination" "$script_path") == "$installed" ]] || fail 'The installed release changed. Run the command again.'
    if [[ -n "$selected" && "$selected" != "$source" && "$source" != - ]]; then
        read_snapshot
        [[ "$snapshot" == "$previous_snapshot" ]] || fail 'The rollback backup has changed. Run --update again.'
    fi
fi

prepare_runtime_args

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
verified=$("${bootstrap[@]}" check "$destination" "$work/controls.json" "$update" "$script_path")
verified_archive=$("${bootstrap[@]}" archive-hash "$work/controls.json")
[[ -z "$selected" || "$verified" == "$selected" ]] || fail 'The verified release does not match the selected version.'
[[ -z "$archive_hash" || "$verified_archive" == "$archive_hash" ]] || fail 'The verified archive does not match the pending update.'
selected=$verified archive_hash=$verified_archive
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
preview_image=
if [[ $("${bootstrap[@]}" has-preview "$work/controls.json") == yes ]]; then
    preview_owner=$(installer_python -c 'from hashlib import sha256; import sys; print(sha256(sys.argv[1].encode()).hexdigest()[:16])' "$destination")
    preview_tag="ilogview-preview:$archive_hash-$preview_owner"
    existing=$(docker image inspect --format '{{.Id}} {{index .Config.Labels "org.ilogview.release.archive"}}' "$preview_tag" 2>/dev/null) || existing=
    if [[ -z "$existing" ]]; then
        printf 'Building the preview renderer.\n'
        "${run[@]}" --network none --mount "$read_mount" --entrypoint tar "$fetcher" -cf - -C /workspace/application/renderer . \
            | docker buildx build --builder default --load --tag "$preview_tag" --label "org.ilogview.release.archive=$archive_hash" -
        existing=$(docker image inspect --format '{{.Id}} {{index .Config.Labels "org.ilogview.release.archive"}}' "$preview_tag")
    fi
    read -r preview_image image_hash <<< "$existing"
    [[ "$preview_image" =~ ^sha256:[a-f0-9]{64}$ && "$image_hash" == "$archive_hash" && "$preview_image" != "$image_id" ]] ||
        fail 'The preview image does not match the verified archive.'
fi
if [[ -z "$phase" ]]; then write_phase prepared; fi
if [[ "$backup_choice" == yes ]]; then
    read_snapshot
    if ! matching_snapshot; then
        [[ "$phase" == prepared && "$snapshot" == "$previous_snapshot" ]] || fail 'The pending rollback backup is missing or has changed.'
        installer_message 'Creating a rollback backup of iLogView %s.\n' 'Tworzenie kopii zapasowej iLogView %s.\n' "$source"
        source_archive=$("${bootstrap[@]}" archive-hash "$destination/.ilogview-public")
        capture_result=0
        "${bootstrap[@]}" rb-capture "$destination" "$source" "$selected" "$script_path" \
            || capture_result=$?
        if ((capture_result != 0)); then
            # Status 3 means the original services and volumes were verified after cleanup.
            if ((capture_result == 3)) &&
                failed_source=$("${bootstrap[@]}" installed "$destination" "$script_path") &&
                failed_archive=$("${bootstrap[@]}" archive-hash "$destination/.ilogview-public") &&
                failed_snapshot=$("${bootstrap[@]}" rb-info "$destination") &&
                [[ "$failed_source" == "$source" && "$failed_archive" == "$source_archive"
                    && "$failed_snapshot" == "$previous_snapshot" ]]; then
                "${bootstrap[@]}" journal-clear "$destination"
            fi
            fail "$(installer_message 'The rollback backup could not be created. The update has not been applied.' \
                'Nie udało się utworzyć kopii zapasowej. Aktualizacja nie została zastosowana.')"
        fi
        read_snapshot
        matching_snapshot || fail 'The new rollback backup does not match the update.'
    fi
fi
write_phase ready
result=0
"${bootstrap[@]}" activate "$destination" "$work/controls.json" "$update" "$image_id" "$script_path" "$preview_image" pending || result=$?
if ((result != 0)); then update_failed "$result"; fi
run_runtime
