#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# Ed25519 release verification key. A release cannot replace this trust anchor.
release_public_key='i73NulhkVCI9IigFS5FqKFRqqM1NNAFx7df7oWuC7ac='

fail() { printf 'Błąd: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'HELP'
iLogView — instalacja na Linuksie przez Docker

  bash install.sh --check
  bash install.sh [--release WERSJA] [--directory KATALOG]
                  [--url ADRES] [--port PORT] [--bind IP] [--project NAZWA]
                  [--tls self-signed|letsencrypt|external] [--email E-MAIL]
                  [--https-port PORT] [--http-port PORT]
  bash install.sh --update [WERSJA] [--directory KATALOG]

Domyślny katalog: ~/ilogview. Domyślny projekt Docker: ilogview.
--check sprawdza wymagania hosta i wypisuje wszystkie wykryte braki.
--release (również --version) wybiera opublikowaną wersję, np. 0.1.0-beta.25.
Przy pierwszej instalacji lub --update bez numeru pobierane jest najnowsze wydanie.
--update aktualizuje istniejącą instalację z zachowaniem hasła, danych i wolumenów.
Przykład instalacji: bash ~/Pobrane/install.sh --url http://192.168.1.50:8080
Przykład aktualizacji: bash ~/ilogview/install.sh --update
Przy pierwszej instalacji uruchom skrypt w terminalu, aby ustawić hasło admina.
Wymagania hosta: Bash, Python 3.9+, curl, lokalny Docker Engine, Compose 2.20+ i Buildx.
HELP
}

check_host() {
    local gaps=() endpoint= compose_version= engine= major= minor= distro= architecture= program=
    distro=$(uname -s)
    architecture=$(uname -m)
    [[ "$distro" == Linux ]] || gaps+=("Linux (wykryto $distro)")
    case "$architecture" in x86_64|aarch64|arm64) ;; *) gaps+=("architektura amd64 lub arm64 (wykryto $architecture)") ;; esac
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
            gaps+=("lokalny kontekst Dockera korzystający z gniazda Unix")
        elif ! engine=$(docker info --format '{{.OSType}}' 2>/dev/null); then
            gaps+=("dostęp do działającego Docker Engine")
        elif [[ "$engine" != linux ]]; then
            gaps+=("Docker Engine uruchamiający kontenery linuksowe")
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
        printf 'Brakujące wymagania iLogView:\n' >&2
        printf ' - %s\n' "${gaps[@]}" >&2
        printf 'Instrukcja Dockera: https://docs.docker.com/engine/install/\n' >&2
        return 1
    fi
    printf 'Wymagania hosta iLogView spełnione.\n'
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
    require(match is not None, 'Nieprawidłowy numer wydania.')
    major, minor, patch, beta = match.groups()
    return (int(major), int(minor), int(patch), beta is None, int(beta or 0))


def unique(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, 'Powtórzony klucz JSON.')
        result[key] = value
    return result


def read_json(path):
    require(path.is_file() and not path.is_symlink() and path.stat().st_size <= MAX_JSON,
            'Nieprawidłowy plik metadanych.')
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
                    require(size <= limit, 'Plik wydania przekracza dozwolony rozmiar.')
                    output.write(data)
            require(transfer.wait() == 0, 'Pobieranie z GitHub Releases nie powiodło się. Sprawdź dostępność wydania i połączenie.')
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
                and release.get('published_at'), 'Wybrane wydanie nie jest opublikowane.')
        return requested, release
    selected = None
    for page in range(1, 21):
        download(f'{API}?per_page=100&page={page}', path, MAX_JSON, api=True)
        releases = read_json(path)
        require(isinstance(releases, list), 'Nieprawidłowa lista wydań.')
        for release in releases:
            tag = release.get('tag_name', '')
            if not tag.startswith('v') or not VERSION.fullmatch(tag[1:]):
                continue
            if release.get('draft') is False and release.get('published_at'):
                value = tag[1:]
                if selected is None or version_key(value) > version_key(selected[0]):
                    selected = (value, release)
        if len(releases) < 100:
            require(selected is not None, 'Nie opublikowano jeszcze żadnego wydania iLogView.')
            return selected
    raise ValueError('Lista wydań jest zbyt długa. Podaj wersję jawnie przez --release.')


def release_asset(release, version, name, maximum):
    expected_url = f'{DOWNLOAD}v{version}/{name}'
    matches = [asset for asset in release['assets'] if asset.get('name') == name]
    require(len(matches) == 1, 'Nie znaleziono kompletnej paczki wydania: ' + name)
    asset = matches[0]
    require(asset.get('state') == 'uploaded' and asset.get('browser_download_url') == expected_url
            and type(asset.get('size')) is int and 0 < asset['size'] <= maximum,
            'Nieprawidłowe metadane pliku wydania: ' + name)
    return expected_url, asset['size']


def verify_signature(path, signature, key):
    require(signature.stat().st_size <= 128, 'Nieprawidłowy podpis wydania.')
    public = base64.b64decode(key, validate=True)
    signature_bytes = base64.b64decode(signature.read_bytes().strip(), validate=True)
    require(len(public) == 32 and len(signature_bytes) == 64, 'Nieprawidłowy klucz lub podpis wydania.')
    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        (directory / 'public.der').write_bytes(bytes.fromhex('302a300506032b6570032100') + public)
        (directory / 'signature').write_bytes(signature_bytes)
        outcome = subprocess.run(['openssl', 'pkeyutl', '-verify', '-pubin', '-keyform', 'DER',
                                  '-inkey', str(directory / 'public.der'), '-rawin', '-in', str(path),
                                  '-sigfile', str(directory / 'signature')], capture_output=True)
        require(outcome.returncode == 0, 'Podpis wydania nie odpowiada kluczowi iLogView.')


def safe_path(name):
    path = PurePosixPath(name)
    require(bool(path.parts) and not path.is_absolute() and str(path) == name
            and '..' not in path.parts and '\\' not in name and ':' not in name
            and not any(ord(char) < 32 or ord(char) == 127 for char in name),
            'Niebezpieczna ścieżka wewnątrz ZIP.')
    forbidden = {'.git', '.hg', '.svn', '.docker.env', '.docker-tls', '.docker-install.lock',
                 '.ilogview-bootstrap', STATE, 'auth.json', 'node_modules', 'tests', 'backups'}
    require(path.parts[0].casefold() != 'storage'
            and not any(part.casefold() in forbidden or part.casefold().startswith('.env') for part in path.parts)
            and not re.search(r'\.(?:key|pem|p8|sqlite3?|db|log)(?:$|[.-])', path.name, re.I),
            'Niedozwolony plik w paczce ZIP.')
    return path


def extract_archive(archive, target):
    with zipfile.ZipFile(archive) as package:
        entries = package.infolist()
        require(0 < len(entries) <= MAX_FILES, 'Nieprawidłowa liczba plików w ZIP.')
        seen = {}
        expanded = 0
        for entry in entries:
            name = entry.orig_filename
            path = safe_path(name)
            mode = entry.external_attr >> 16
            require(not entry.is_dir() and stat.S_IFMT(mode) in (0, stat.S_IFREG)
                    and not (mode & 0o7000) and not (entry.flag_bits & 1),
                    'Niedozwolony typ, uprawnienia lub szyfrowanie pliku w ZIP.')
            require(name.casefold() not in seen, 'Powtórzona nazwa pliku w ZIP.')
            seen[name.casefold()] = path
            expanded += entry.file_size
            require(expanded <= MAX_EXPANDED, 'Paczka jest zbyt duża po rozpakowaniu.')
        directories = {}
        for path in seen.values():
            for parent in path.parents:
                if parent == PurePosixPath('.'):
                    break
                folded = str(parent).casefold()
                require(folded not in seen and (folded not in directories or directories[folded] == parent),
                        'Konflikt nazw plików i katalogów w ZIP.')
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
            'Brak podpisanego manifestu w ZIP.')
    verify_signature(root / 'release.json', root / 'release.sig', key)
    manifest = read_json(root / 'release.json')
    prerelease = not version_key(version)[3]
    require(set(manifest) == {'schema', 'product', 'version', 'channel', 'prerelease', 'php', 'files'}
            and type(manifest['schema']) is int and manifest['schema'] == 1 and manifest['product'] == 'ilogview-core'
            and manifest['version'] == version and manifest['prerelease'] is prerelease
            and manifest['channel'] == ('beta' if prerelease else 'stable')
            and manifest['php'] == '>=8.3.0 <9.0.0' and isinstance(manifest['files'], dict),
            'Manifest nie odpowiada wybranemu wydaniu iLogView.')
    files = manifest['files']
    required = (set(CONTROL_NAMES) - {'release.json', 'release.sig'}) | {
        'Dockerfile', 'artisan', 'vendor/autoload.php', 'public/build/manifest.json',
        'docker/entrypoint.sh', 'docker/packaged-runtime',
    }
    actual = {path.relative_to(root).as_posix() for path in root.rglob('*') if path.is_file()}
    require(required <= set(files) and actual == set(files) | {'release.json', 'release.sig'},
            'Zawartość ZIP nie odpowiada podpisanemu manifestowi.')
    for name, sha in files.items():
        target = root / safe_path(name)
        require(isinstance(sha, str) and SHA.fullmatch(sha) and digest(target) == sha,
                'Suma kontrolna pliku nie odpowiada manifestowi: ' + name)
    require((root / 'VERSION').read_text().strip() == version, 'Niezgodna wersja w ZIP.')
    require((root / 'docker/packaged-runtime').read_text().strip() == '1', 'Nieznany format obrazu wydania.')
    require((root / 'compose.yaml').read_bytes().startswith(BUILD_HEADER.encode()), 'Nieznany format Compose wydania.')


def fetch(requested, key):
    workspace = Path('/workspace')
    version, release = select_release(requested, workspace / 'github-release.json')
    filename = f'ilogview-{version}.zip'
    signature = workspace / (filename + '.sig')
    archive = workspace / filename
    for path, maximum in ((archive, MAX_ARCHIVE), (signature, 128)):
        url, size = release_asset(release, version, path.name, maximum)
        require(download(url, path, size) == size, 'Pobieranie zwróciło niekompletny plik wydania.')
    verify_signature(archive, signature, key)
    application = workspace / 'application'
    extract_archive(archive, application)
    validate_manifest(application, version, key)
    controls = {}
    for name in CONTROL_NAMES:
        path = application / name
        limit = 8 * 1024**2 if name == 'release.json' else 1024**2
        require(path.stat().st_size <= limit, 'Plik sterujący wydania jest zbyt duży.')
        controls[name] = base64.b64encode(path.read_bytes()).decode('ascii')
    print(json.dumps({'version': version, 'archive_sha256': digest(archive), 'controls': controls}))


def source_inventory(root):
    result = {}
    for path in root.iterdir():
        if path.name in RUNTIME or path.name == STATE:
            continue
        require(not path.is_symlink(), 'Dowiązanie w katalogu instalacji.')
        if path.name == 'docker':
            require(path.is_dir(), 'Nieprawidłowy katalog docker.')
            for file in path.iterdir():
                require(file.is_file() and not file.is_symlink(), 'Nieprawidłowy plik w katalogu docker.')
                result[file.relative_to(root).as_posix()] = digest(file)
        else:
            require(path.is_file(), 'Nieoczekiwany katalog w instalacji: ' + path.name)
            result[path.name] = digest(path)
    return result


def validate_runtime(root):
    settings, tls = (root / name for name in RUNTIME)
    require(not settings.is_symlink() and (not settings.exists() or settings.is_file()), 'Nieprawidłowy plik .docker.env.')
    require(not tls.is_symlink() and (not tls.exists() or tls.is_dir()), 'Nieprawidłowy katalog .docker-tls.')
    if tls.exists():
        require(all(not path.is_symlink() and (path.is_dir() or path.is_file()) for path in tls.rglob('*')),
                'Nieprawidłowy plik w .docker-tls.')


def installed(root):
    require(root.is_dir() and not root.is_symlink(), 'Katalog docelowy nie jest zarządzaną instalacją iLogView.')
    state = read_json(root / STATE)
    require(set(state) == {'schema', 'version', 'archive_sha256', 'files'} and state['schema'] == 1
            and SHA.fullmatch(state['archive_sha256'])
            and set(state['files']) == HOST_NAMES,
            'Katalog docelowy nie jest zarządzaną instalacją iLogView.')
    version_key(state['version'])
    validate_runtime(root)
    require(source_inventory(root) == state['files'], 'Pliki instalatora zostały zmienione lokalnie.')
    return state


def initial_directory(root, script):
    require(root.is_dir() and not root.is_symlink(), 'Katalog docelowy musi być zwykłym katalogiem.')
    files = list(root.iterdir())
    if files:
        require(len(files) == 1 and files[0].name == 'install.sh'
                and files[0].is_file() and not files[0].is_symlink() and digest(files[0]) == digest(script),
                'Katalog zawiera inne pliki. Wybierz oddzielny katalog instalacji.')


def current_installation(root, script):
    if not root.exists():
        return None
    if (root / STATE).exists():
        return installed(root)
    initial_directory(root, script)
    return None


def check_release(root, release, update, script):
    new_version = version_key(release['version'])
    require(SHA.fullmatch(release['archive_sha256']), 'Nieprawidłowy skrót paczki.')
    saved = current_installation(root, script)
    if saved:
        old_version = version_key(saved['version'])
        require(new_version >= old_version, 'Cofnięcie wersji mogłoby uszkodzić dane aplikacji.')
        if new_version == old_version:
            require(saved['archive_sha256'] == release['archive_sha256'], 'Opublikowane wydanie zostało zmienione.')
        else:
            require(update, 'Użyj --update, aby zainstalować nowsze wydanie.')
    return release['version']


def activate(root, release, update, image_id, script):
    version = check_release(root, release, update, script)
    require(image_id.startswith('sha256:') and SHA.fullmatch(image_id[7:]), 'Nieprawidłowy identyfikator obrazu.')
    require(set(release['controls']) == set(CONTROL_NAMES), 'Niekompletne pliki sterujące.')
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
        require(content.startswith(BUILD_HEADER), 'Nieznany format Compose wydania.')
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
                    raise RuntimeError('Przerwano aktywację. Zachowano poprzednie pliki w ' + str(backup)) from error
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
                print('Port panelu:', url.port or (443 if url.scheme == 'https' else 80))
                return
    raise ValueError('Nie udało się odczytać zapisanego adresu panelu.')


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
        sys.exit('Błąd: ' + str(error))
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
    [[ -z "$requested" ]] || fail 'Podaj numer wydania tylko raz.'
    requested=${1#v}
    [[ "$requested" =~ ^(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})(-beta\.(0|[1-9][0-9]{0,8}))?$ ]] || fail 'Podaj wersję X.Y.Z lub X.Y.Z-beta.N.'
}

if [[ "${1:-}" == --check ]]; then
    (($# == 1)) || fail '--check przyjmuje tylko jedno polecenie.'
    check=true
fi
while (($#)); do
    case "$1" in
        --help|-h) usage; exit 0 ;;
        --check) [[ "$check" == true ]] || fail 'Uruchom --check jako osobne polecenie.'; shift ;;
        --update)
            [[ "$update" == false ]] || fail 'Podaj --update tylko raz.'
            update=true
            shift
            if (($#)) && [[ "$1" != -* ]]; then select_version "$1"; shift; fi ;;
        --release|--version|--directory|--url|--project|--port|--bind|--tls|--email|--https-port|--http-port)
            (($# >= 2)) && [[ -n "$2" && "$2" != --* ]] || fail "Brak wartości dla $1."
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
        *) fail "Nieznany argument: $1. Użyj --help." ;;
    esac
done

check_host
[[ "$check" == false ]] || exit 0

script_path=$(python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).resolve())' "${BASH_SOURCE[0]}")
[[ -f "$script_path" ]] || fail 'Zapisz install.sh jako plik, a następnie uruchom go przez bash.'
if [[ -z "$destination" ]]; then
    if [[ -f "${script_path%/*}/.ilogview-public" ]]; then
        destination=${script_path%/*}
    else
        destination="$HOME/ilogview"
    fi
fi
[[ "$destination" != *$'\n'* && ! -L "$destination" ]] || fail 'Nieprawidłowy katalog docelowy.'
destination=$(python3 - "$destination" <<'RESOLVE'
from pathlib import Path
import sys

destination = Path(sys.argv[1]).resolve()
if destination in (Path('/'), Path.home().resolve()) or '\n' in str(destination):
    sys.exit('Błąd: Wybierz osobny katalog iLogView.')
print(destination)
RESOLVE
)
[[ "$project" =~ ^[a-z0-9][a-z0-9_-]{0,50}$ ]] || fail 'Nieprawidłowa nazwa projektu.'
[[ "$port" =~ ^[0-9]{1,5}$ ]] && ((10#$port >= 1 && 10#$port <= 65535)) || fail 'Podaj port w zakresie 1–65535.'
port=$((10#$port))

if [[ "$update" == true && ! -f "$destination/.ilogview-public" ]]; then
    fail 'Pod wskazanym adresem nie znaleziono instalacji do aktualizacji. Przy pierwszej instalacji pomiń --update.'
fi
if [[ ! -f "$destination/.docker.env" && ( ! -t 0 || ! -t 1 ) ]]; then
    fail 'Pierwsza instalacja wymaga terminala do ustawienia hasła administratora.'
fi
mkdir -p -- "$(dirname -- "$destination")"
lock="$destination.install.lock"
mkdir -- "$lock" 2>/dev/null || fail "Instalator już działa lub blokada pozostała po jego przerwaniu: $lock"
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
work=$(mktemp -d "${TMPDIR:-/tmp}/ilogview-install.XXXXXXXX")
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
        read -r -p "Adres iLogView dostępny dla iPhone'a [$default_url]: " url
        url=${url:-$default_url}
        has_url=true
    fi
fi
if [[ "$has_url" == true ]]; then
    url=${url%/}
    [[ "$url" =~ ^https?://([a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?|\[[a-fA-F0-9:]+\])(:[0-9]{1,5})?$ ]] || fail 'Podaj pełny adres HTTP lub HTTPS bez ścieżki.'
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

printf 'Przygotowuję narzędzie weryfikacji w Dockerze.\n'
docker buildx build --builder default --load --iidfile "$work/fetcher-id" "$work/builder"
fetcher=$(<"$work/fetcher-id")
[[ "$fetcher" =~ ^sha256:[a-f0-9]{64}$ ]] || fail 'Docker nie zwrócił identyfikatora narzędzia weryfikacji.'
volume="ilogview-release-work-${work##*.}"
if docker volume inspect "$volume" >/dev/null 2>&1; then
    volume=
    fail 'Nie można zarezerwować unikatowego wolumenu wydania.'
fi
docker volume create --label org.ilogview.release-work=true "$volume" >/dev/null
run=(docker run --rm --read-only --tmpfs /tmp --cap-drop ALL --security-opt no-new-privileges)
write_mount="type=volume,source=$volume,target=/workspace"
read_mount="$write_mount,readonly"
printf 'Pobieram i weryfikuję wydanie iLogView wewnątrz Dockera.\n'
"${run[@]}" --mount "$write_mount" "$fetcher" fetch "$requested" "$release_public_key" > "$work/controls.json"
selected=$(python3 "$work/builder/bootstrap.py" check "$destination" "$work/controls.json" "$update" "$script_path")
archive_hash=$(python3 "$work/builder/bootstrap.py" archive-hash "$work/controls.json")
tag="ilogview-release:$archive_hash"

existing=$(docker image inspect --format '{{.Id}} {{index .Config.Labels "org.ilogview.release.archive"}}' "$tag" 2>/dev/null) || existing=
if [[ -z "$existing" ]]; then
    printf 'Buduję obraz iLogView %s.\n' "$selected"
    "${run[@]}" --network none --mount "$read_mount" --entrypoint tar "$fetcher" -cf - -C /workspace/application . \
        | docker buildx build --builder default --load --tag "$tag" --label "org.ilogview.release.archive=$archive_hash" -
    existing=$(docker image inspect --format '{{.Id}} {{index .Config.Labels "org.ilogview.release.archive"}}' "$tag")
fi
read -r image_id image_hash <<< "$existing"
[[ "$image_id" =~ ^sha256:[a-f0-9]{64}$ && "$image_hash" == "$archive_hash" ]] || fail 'Obraz Docker nie odpowiada zweryfikowanej paczce.'
python3 "$work/builder/bootstrap.py" activate "$destination" "$work/controls.json" "$update" "$image_id" "$script_path"
bash "$destination/runtime.sh" "${runtime_args[@]}"
printf '\niLogView %s — katalog instalacji: %s\n' "$selected" "$destination"
python3 "$work/builder/bootstrap.py" port "$destination"
