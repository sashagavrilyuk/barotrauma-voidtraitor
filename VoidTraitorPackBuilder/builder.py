from __future__ import annotations

import codecs
import copy
import json
import os
import re
import shutil
import xml.etree.ElementTree as ET
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent
CONFIG_PATH = BASE_DIR / "mods.json"
CUSTOM_DIR = BASE_DIR / "Custom"
OVERRIDES_DIR = BASE_DIR / "Overrides"
LOCAL_WORKSHOP_DIR = BASE_DIR / "LocalWorkshop"
BUILD_DIR = BASE_DIR / "Build"
BAROTRAUMA_APP_ID = "602960"
TEXT_EXTENSIONS = {".xml", ".lua", ".json", ".txt", ".cfg"}
OTHER_MODDIR_PATTERN = re.compile(r"%ModDir:(.+?)%", re.IGNORECASE)
ANY_MODDIR_PATTERN = re.compile(r"%ModDir(?::.+?)?%", re.IGNORECASE)
# Встроенные пакеты Barotrauma 1.15+ (включая DLC Home & Harbor)
BUILTIN_MODDIRS = {"dlc", "vanilla", "home & harbor"}


def fail(message: str) -> None:
    print(f"\nERROR: {message}")
    raise SystemExit(1)


def load_config() -> dict:
    try:
        return json.loads(CONFIG_PATH.read_text(encoding="utf-8"))
    except FileNotFoundError:
        fail(f"Не найден {CONFIG_PATH.name}")
    except json.JSONDecodeError as exc:
        fail(f"Ошибка в {CONFIG_PATH.name}: {exc}")


def find_steam_install_dirs() -> list[Path]:
    candidates: list[Path] = []

    if os.name == "nt":
        import winreg

        registry_locations = (
            (winreg.HKEY_CURRENT_USER, r"Software\Valve\Steam", "SteamPath"),
            (winreg.HKEY_CURRENT_USER, r"Software\Valve\Steam", "SteamExe"),
            (winreg.HKEY_LOCAL_MACHINE, r"SOFTWARE\WOW6432Node\Valve\Steam", "InstallPath"),
            (winreg.HKEY_LOCAL_MACHINE, r"SOFTWARE\Valve\Steam", "InstallPath"),
        )
        for root_key, subkey, value_name in registry_locations:
            try:
                with winreg.OpenKey(root_key, subkey) as key:
                    raw_value, _ = winreg.QueryValueEx(key, value_name)
            except OSError:
                continue
            value = str(raw_value).strip()
            if not value:
                continue
            path = Path(value)
            if value_name == "SteamExe":
                path = path.parent
            candidates.append(path)

        for env_var in ("PROGRAMFILES(X86)", "PROGRAMFILES"):
            base = os.environ.get(env_var)
            if base:
                candidates.append(Path(base) / "Steam")
    else:
        home = Path.home()
        candidates.extend([
            home / ".local" / "share" / "Steam",
            home / ".steam" / "steam",
            home / ".steam" / "root",
            home / "Library" / "Application Support" / "Steam",
        ])

    unique: list[Path] = []
    seen: set[str] = set()
    for path in candidates:
        try:
            resolved = path.resolve()
        except OSError:
            resolved = path
        key = str(resolved).casefold()
        if key not in seen and resolved.is_dir():
            seen.add(key)
            unique.append(resolved)
    return unique


def find_steam_libraries() -> list[Path]:
    libraries: list[Path] = []
    seen: set[str] = set()

    def add_library(path: Path) -> None:
        try:
            resolved = path.resolve()
        except OSError:
            resolved = path
        key = str(resolved).casefold()
        if key not in seen and resolved.is_dir():
            seen.add(key)
            libraries.append(resolved)

    path_pattern = re.compile(r'"path"\s+"([^"]+)"', re.IGNORECASE)
    legacy_pattern = re.compile(r'"\d+"\s+"([A-Za-z]:\\\\[^"]+|/[^"]+)"')

    for steam_dir in find_steam_install_dirs():
        add_library(steam_dir)
        for vdf_rel in ("steamapps/libraryfolders.vdf", "config/libraryfolders.vdf"):
            vdf_path = steam_dir / vdf_rel
            if not vdf_path.is_file():
                continue
            try:
                text = vdf_path.read_text(encoding="utf-8", errors="ignore")
            except OSError:
                continue
            for pattern in (path_pattern, legacy_pattern):
                for match in pattern.finditer(text):
                    raw_path = match.group(1).replace("\\\\", "\\").strip()
                    if raw_path:
                        add_library(Path(raw_path))

    return libraries


def find_steam_workshop_root(expected_ids: set[str]) -> Path | None:
    best_path: Path | None = None
    best_score: tuple[int, int, int] = (-1, -1, -1)

    for lib in find_steam_libraries():
        workshop_dir = lib / "steamapps" / "workshop" / "content" / BAROTRAUMA_APP_ID
        if not workshop_dir.is_dir():
            continue

        has_game = int(
            (lib / "steamapps" / f"appmanifest_{BAROTRAUMA_APP_ID}.acf").is_file()
            or (lib / "steamapps" / "common" / "Barotrauma").is_dir()
        )
        matched_mods = sum(
            1 for mod_id in expected_ids if (workshop_dir / mod_id / "filelist.xml").is_file()
        )
        try:
            has_any = int(any(workshop_dir.iterdir()))
        except OSError:
            has_any = 0

        score = (has_game, matched_mods, has_any)
        if score > best_score:
            best_score = score
            best_path = workshop_dir

    return best_path


def workshop_root_from_config(config: dict) -> Path:
    configured = str(config.get("workshop_root", "")).strip()
    if configured:
        return Path(os.path.expandvars(configured)).expanduser()

    expected_ids = {
        str(mod.get("workshop_id", "")).strip()
        for mod in config.get("mods", [])
        if isinstance(mod, dict) and str(mod.get("workshop_id", "")).strip()
    }

    steam_workshop = find_steam_workshop_root(expected_ids)
    if steam_workshop is not None:
        return steam_workshop

    local_app_data = os.environ.get("LOCALAPPDATA")
    if local_app_data:
        appdata_workshop = (
            Path(local_app_data)
            / "Daedalic Entertainment GmbH"
            / "Barotrauma"
            / "WorkshopMods"
            / "Installed"
        )
        if appdata_workshop.is_dir():
            print("WARNING: папка Steam Workshop (602960) не найдена, используется кэш AppData.")
            return appdata_workshop

    fail(
        "Не удалось автоматически найти папку Steam Workshop для Barotrauma (602960). "
        "Укажи путь вручную в workshop_root в mods.json."
    )


def resolve_mod_source(workshop_root: Path, workshop_id: str, target_folder: str) -> tuple[Path, str]:
    workshop_source = workshop_root / workshop_id
    if (workshop_source / "filelist.xml").is_file():
        return workshop_source, "workshop"

    for local_candidate in (LOCAL_WORKSHOP_DIR / workshop_id, LOCAL_WORKSHOP_DIR / target_folder):
        if (local_candidate / "filelist.xml").is_file():
            return local_candidate, "local"

    fail(
        f"{target_folder}: не найден Workshop-мод {workshop_id} "
        f"(искал в {workshop_root} и {LOCAL_WORKSHOP_DIR}). "
        "Проверь подписку или скопируй удалённый мод в папку LocalWorkshop рядом со сборщиком."
    )


def read_text_preserve_encoding(path: Path) -> tuple[str, str]:
    data = path.read_bytes()
    if data.startswith(codecs.BOM_UTF8):
        return data.decode("utf-8-sig"), "utf-8-sig"
    if data.startswith(codecs.BOM_UTF16_LE) or data.startswith(codecs.BOM_UTF16_BE):
        return data.decode("utf-16"), "utf-16"
    return data.decode("utf-8"), "utf-8"


def write_text_preserve_encoding(path: Path, text: str, encoding: str) -> None:
    path.write_text(text, encoding=encoding, newline="")


def prefix_moddir_text(text: str, target_folder: str) -> str:
    prefix = f"%ModDir%/{target_folder}"
    pattern = re.compile(
        r"%ModDir%(?![\\/]" + re.escape(target_folder) + r"(?:[\\/]|$))",
        re.IGNORECASE,
    )
    return pattern.sub(lambda _: prefix, text)


def rewrite_named_moddirs(text: str, named_moddirs: dict[str, str]) -> str:
    def replace(match: re.Match[str]) -> str:
        target_folder = named_moddirs.get(match.group(1).strip().casefold())
        if target_folder is None:
            return match.group(0)
        return f"%ModDir%/{target_folder}"

    return OTHER_MODDIR_PATTERN.sub(replace, text)


def rewrite_moddir_text(text: str, target_folder: str | None, named_moddirs: dict[str, str]) -> str:
    # Bare %ModDir% belongs to the source mod (when target_folder is set).
    # Named %ModDir:...% references are resolved afterwards so the generated
    # %ModDir% is not prefixed a second time.
    if target_folder:
        text = prefix_moddir_text(text, target_folder)
    return rewrite_named_moddirs(text, named_moddirs)


def rewrite_moddir_file(path: Path, target_folder: str | None, named_moddirs: dict[str, str]) -> None:
    if not path.is_file() or path.suffix.lower() not in TEXT_EXTENSIONS:
        return
    try:
        text, encoding = read_text_preserve_encoding(path)
    except UnicodeError:
        return
    if "%moddir" not in text.casefold():
        return
    updated = rewrite_moddir_text(text, target_folder, named_moddirs)
    if updated != text:
        write_text_preserve_encoding(path, updated, encoding)


def rewrite_moddir_references(folder: Path, target_folder: str, named_moddirs: dict[str, str]) -> None:
    for path in folder.rglob("*"):
        rewrite_moddir_file(path, target_folder, named_moddirs)


def rewrite_node_paths(node: ET.Element, target_folder: str, named_moddirs: dict[str, str]) -> None:
    prefix = f"%ModDir%/{target_folder}"
    for current in node.iter():
        for key, value in list(current.attrib.items()):
            if ANY_MODDIR_PATTERN.search(value):
                current.set(key, rewrite_moddir_text(value, target_folder, named_moddirs))

        file_value = current.attrib.get("file")
        if file_value and not ANY_MODDIR_PATTERN.search(file_value):
            normalized = file_value.replace("\\", "/").lstrip("/")
            if not re.match(r"^[A-Za-z]+://", normalized):
                current.set("file", f"{prefix}/{normalized}")


def normalize_excludes(raw: object, target_folder: str) -> set[str]:
    if raw is None:
        return set()
    if not isinstance(raw, list):
        fail(f"{target_folder}: exclude в mods.json должен быть списком путей")

    result: set[str] = set()
    for value in raw:
        path = str(value).replace("\\", "/").strip().strip("/")
        if not path:
            continue
        if path == ".." or path.startswith("../") or "/../" in path:
            fail(f"{target_folder}: недопустимый exclude-путь '{value}'")
        result.add(path.casefold())
    return result


def is_excluded(relative: Path, excludes: set[str]) -> bool:
    normalized = relative.as_posix().strip("/").casefold()
    return any(normalized == excluded or normalized.startswith(excluded + "/") for excluded in excludes)


def copy_package(source: Path, destination: Path, excludes: set[str]) -> int:
    destination.mkdir(parents=True, exist_ok=True)
    excluded_files = 0
    for path in source.rglob("*"):
        relative = path.relative_to(source)
        if len(relative.parts) == 1 and relative.name.casefold() == "filelist.xml":
            continue
        if is_excluded(relative, excludes):
            if path.is_file():
                excluded_files += 1
            continue

        target = destination / relative
        if path.is_dir():
            target.mkdir(parents=True, exist_ok=True)
        else:
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(path, target)
    return excluded_files


def lua_quote(value: str) -> str:
    return value.replace("\\", "\\\\").replace('"', '\\"')


def check_unsupported_code_mod(source: Path, target_folder: str) -> None:
    if (source / "ModConfig.xml").exists():
        fail(
            f"{target_folder}: найден ModConfig.xml (нативный код-мод 1.15 / C#-плагин). "
            "Его нельзя вшивать внутрь общего пака — оставь его отдельным Workshop-модом "
            "и добавь ID в exclude_dependency_ids / external_moddirs."
        )

    csharp_dir = source / "CSharp"
    has_csharp = csharp_dir.is_dir() and any(
        p.is_file() and p.suffix.lower() in {".cs", ".dll"} for p in csharp_dir.rglob("*")
    )
    has_root_dll = any(p.is_file() and p.suffix.lower() == ".dll" for p in source.iterdir())
    if has_csharp or has_root_dll:
        fail(
            f"{target_folder}: обнаружен C#-код (папка CSharp или .dll). "
            "C#-моды нельзя вкладывать в подпапку общего пака — подключай их отдельным Workshop-модом."
        )


def collect_lua_autoruns(destination: Path, target_folder: str) -> tuple[list[tuple[str, str]], bool]:
    lua_root = destination / "Lua"
    if not lua_root.is_dir():
        return [], False

    scripts: list[tuple[str, str]] = []
    for autorun_name in ("ForcedAutorun", "Autorun"):
        source_autorun = lua_root / autorun_name
        if not source_autorun.is_dir():
            continue

        files = sorted((p for p in source_autorun.rglob("*.lua") if p.is_file()), key=lambda p: p.as_posix().lower())
        for script in files:
            scripts.append((target_folder, script.relative_to(destination).as_posix()))

    return scripts, True


def guard_bundled_autorun(path: Path, target_folder: str, relative_script: str) -> None:
    text, encoding = read_text_preserve_encoding(path)
    if text.startswith("-- VoidTraitorPackBuilder bundled autorun guard"):
        return

    newline = "\r\n" if "\r\n" in text else "\n"
    marker = lua_quote(f"{target_folder}/{relative_script}")
    guard = newline.join([
        "-- VoidTraitorPackBuilder bundled autorun guard",
        f'local __vtpackBundledAutorun = "{marker}"',
        'if rawget(_G, "__VTPACK_BUNDLED_AUTORUN") ~= __vtpackBundledAutorun then return end',
        "",
    ])
    write_text_preserve_encoding(path, guard + text, encoding)


def order_bundled_lua(
    autoruns: list[tuple[str, str]],
    lua_folders: list[str],
    configured_order: list[str],
    all_target_folders: set[str],
) -> tuple[list[tuple[str, str]], list[str]]:
    if not configured_order:
        return autoruns, lua_folders

    known_lua = {folder.casefold(): folder for folder in lua_folders}
    known_all = {folder.casefold() for folder in all_target_folders}
    ordered: list[str] = []
    seen: set[str] = set()
    for name in configured_order:
        key = str(name).strip().casefold()
        if not key:
            continue
        if key not in known_lua:
            if key in known_all:
                print(f"WARNING: lua_order: мод '{name}' не содержит папки Lua/, пропущен.")
                continue
            fail(f"lua_order: мод '{name}' не найден среди собираемых модов")
        if key in seen:
            fail(f"lua_order: мод '{name}' указан дважды")
        seen.add(key)
        ordered.append(known_lua[key])

    ordered.extend(folder for folder in lua_folders if folder.casefold() not in seen)
    rank = {folder.casefold(): i for i, folder in enumerate(ordered)}
    return sorted(autoruns, key=lambda item: rank[item[0].casefold()]), ordered


def generate_lua_loader(
    output: Path,
    autoruns: list[tuple[str, str]],
    lua_folders: list[str],
) -> None:
    if not autoruns:
        return

    wrapper_dir = output / "Lua" / "Autorun"
    wrapper_dir.mkdir(parents=True, exist_ok=True)

    lines = [
        "-- Generated by VoidTraitorPackBuilder. Do not edit.",
        "local packPath = table.pack(...)[1]",
        "",
        "-- Keep LuaCs module paths belonging to every other enabled Lua mod.",
        "local modulePaths = {}",
        "for i = 1, #package.path do",
        "    modulePaths[#modulePaths + 1] = package.path[i]",
        "end",
        "",
        "local function addModulePath(path)",
        "    for i = 1, #modulePaths do",
        "        if modulePaths[i] == path then return end",
        "    end",
        "    modulePaths[#modulePaths + 1] = path",
        "end",
        "",
        'addModulePath(packPath .. "/Lua/?.lua")',
    ]
    for target_folder in lua_folders:
        lines.append(f'addModulePath(packPath .. "/{lua_quote(target_folder)}/Lua/?.lua")')
    lines.extend([
        "setmodulepaths(modulePaths)",
        "package.path = modulePaths",
        "",
        "local function runBundled(modFolder, scriptPath)",
        '    local modPath = packPath .. "/" .. modFolder',
        '    local chunk, loadError = loadfile(modPath .. "/" .. scriptPath)',
        '    if chunk == nil then error(loadError, 0) end',
        "",
        '    local markerName = "__VTPACK_BUNDLED_AUTORUN"',
        '    local previousMarker = rawget(_G, markerName)',
        '    _G[markerName] = modFolder .. "/" .. scriptPath',
        '    local ok, runError = pcall(chunk, modPath)',
        '    _G[markerName] = previousMarker',
        '    if not ok then error(runError, 0) end',
        "end",
        "",
    ])

    for target_folder, relative_script in autoruns:
        lines.append(
            f'runBundled("{lua_quote(target_folder)}", "{lua_quote(relative_script)}")'
        )

    lines.append("")
    (wrapper_dir / "__vtpack_bundled_loader.lua").write_text(
        "\n".join(lines), encoding="utf-8", newline="\n"
    )


def find_case_insensitive(root: Path, relative: str) -> Path | None:
    current = root
    for part in relative.replace("\\", "/").split("/"):
        if not part or part == ".":
            continue
        if not current.is_dir():
            return None

        entries = list(current.iterdir())
        exact_matches = [entry for entry in entries if entry.name == part]
        if len(exact_matches) == 1:
            current = exact_matches[0]
            continue

        lowered = part.casefold()
        matches = [entry for entry in entries if entry.name.casefold() == lowered]
        if len(matches) != 1:
            return None
        current = matches[0]
    return current


def normalize_filelist_case(root: ET.Element, output: Path) -> None:
    prefix = "%ModDir%/"
    for node in root.iter():
        value = node.attrib.get("file")
        if not value:
            continue
        normalized = value.replace("\\", "/")
        if not normalized.casefold().startswith(prefix.casefold()):
            continue
        relative = normalized[len(prefix):]
        resolved = find_case_insensitive(output, relative)
        if resolved is not None:
            node.set("file", prefix + resolved.relative_to(output).as_posix())


def validate_filelist(root: ET.Element, output: Path) -> list[str]:
    missing: list[str] = []
    prefix = "%ModDir%/"
    for node in root.iter():
        value = node.attrib.get("file")
        if not value:
            continue
        normalized = value.replace("\\", "/")
        if not normalized.casefold().startswith(prefix.casefold()):
            continue
        relative = normalized[len(prefix):]
        resolved = find_case_insensitive(output, relative)
        if resolved is None or resolved.relative_to(output).as_posix() != relative:
            missing.append(value)
    return missing


def is_checkable_moddir_path(value: str) -> bool:
    normalized = value.replace("\\", "/")
    if not normalized.lower().startswith("%moddir%/"):
        return False
    relative = normalized[len("%ModDir%/"):]
    if "[gender]" in relative.casefold():
        return False
    return not any(ch in relative for ch in (";", "|", "<", ">", "*", "?"))


def collect_source_broken_references(
    prepared_mods: list[tuple],
    named_moddirs: dict[str, str],
) -> set[tuple[Path, str]]:
    sources_by_target = {target_folder: source for _, target_folder, _, source, _, _ in prepared_mods}
    broken: set[tuple[Path, str]] = set()

    for _, target_folder, _, source, _, _ in prepared_mods:
        for xml_path in source.rglob("*.xml"):
            if xml_path.name.casefold() == "filelist.xml":
                continue
            try:
                root = ET.parse(xml_path).getroot()
            except ET.ParseError:
                continue

            for node in root.iter():
                for value in node.attrib.values():
                    normalized = value.replace("\\", "/")
                    match = re.match(r"^%ModDir(?::(.+?))?%/(.+)$", normalized, re.IGNORECASE)
                    if not match:
                        continue
                    relative = match.group(2)
                    if "[gender]" in relative.casefold():
                        continue
                    if any(ch in relative for ch in (";", "|", "<", ">", "*", "?")):
                        continue

                    named = match.group(1)
                    referenced_source = source
                    if named:
                        referenced_target = named_moddirs.get(named.strip().casefold())
                        if referenced_target is None:
                            continue
                        referenced_source = sources_by_target[referenced_target]

                    if find_case_insensitive(referenced_source, relative) is not None:
                        continue

                    output_xml = Path(target_folder) / xml_path.relative_to(source)
                    rewritten = rewrite_moddir_text(value, target_folder, named_moddirs)
                    if is_checkable_moddir_path(rewritten):
                        broken.add((output_xml, rewritten))

    return broken


def validate_xml_moddir_references(
    output: Path,
    source_broken: set[tuple[Path, str]],
    external_moddirs: set[str],
) -> tuple[list[tuple[Path, str]], list[tuple[Path, str]]]:
    allowed_external = BUILTIN_MODDIRS | external_moddirs
    missing: list[tuple[Path, str]] = []
    inherited: list[tuple[Path, str]] = []

    for xml_path in output.rglob("*.xml"):
        try:
            root = ET.parse(xml_path).getroot()
        except ET.ParseError:
            # Barotrauma will report malformed XML itself; this validator only checks paths.
            continue

        rel_xml = xml_path.relative_to(output)
        for node in root.iter():
            for value in node.attrib.values():
                named_matches = list(OTHER_MODDIR_PATTERN.finditer(value))
                if named_matches:
                    for named in named_matches:
                        token = named.group(1).strip().casefold()
                        if token not in allowed_external:
                            missing.append((rel_xml, value))
                            break
                    continue

                if not is_checkable_moddir_path(value):
                    continue
                normalized = value.replace("\\", "/")
                relative = normalized[len("%ModDir%/"):]
                if find_case_insensitive(output, relative) is not None:
                    continue

                entry = (rel_xml, value)
                if entry in source_broken:
                    inherited.append(entry)
                else:
                    missing.append(entry)

    return missing, inherited


def normalized_filelist_relative(value: str) -> str | None:
    normalized = value.replace("\\", "/")
    prefix = "%ModDir%/"
    if not normalized.casefold().startswith(prefix.casefold()):
        return None
    return normalized[len(prefix):].lstrip("/")


def source_name_from_relative(relative: str) -> str:
    parts = relative.replace("\\", "/").split("/")
    return parts[0] if len(parts) > 1 else "Custom"


def collect_override_prefabs(file_type: str, root: ET.Element) -> list[tuple[str, str, bool, ET.Element]]:
    result: list[tuple[str, str, bool, ET.Element]] = []
    content_type = file_type.casefold()

    def visit(node: ET.Element, overriding: bool) -> None:
        name = str(node.tag).split("}")[-1].casefold()
        if name == "override":
            for child in list(node):
                visit(child, True)
            return

        if content_type == "item":
            if name == "items":
                for child in list(node):
                    visit(child, overriding)
            elif name == "item":
                identifier = node.attrib.get("identifier", "").strip().casefold()
                if identifier:
                    result.append(("item", identifier, overriding, node))
            return

        if content_type == "afflictions":
            if name == "afflictions":
                for child in list(node):
                    visit(child, overriding)
            else:
                identifier = node.attrib.get("identifier", "").strip().casefold()
                if identifier:
                    result.append((name, identifier, overriding, node))
            return

        if content_type == "randomevents":
            if name == "randomevents":
                for child in list(node):
                    visit(child, overriding)
            elif name == "eventset":
                identifier = node.attrib.get("identifier", "").strip().casefold()
                if identifier:
                    result.append(("eventset", identifier, overriding, node))
            elif name == "eventprefabs":
                for child in list(node):
                    identifier = child.attrib.get("identifier", "").strip().casefold()
                    if identifier:
                        kind = str(child.tag).split("}")[-1].casefold()
                        result.append((kind, identifier, overriding, child))
            return

        if content_type == "particles":
            if name in {"particles", "prefabs"}:
                for child in list(node):
                    visit(child, overriding)
            elif name != "clear":
                # ParticlePrefab uses the XML element name itself as the identifier.
                result.append(("particle", name, overriding, node))

    visit(root, False)
    return result


def write_modified_xml(path: Path, root: ET.Element, encoding: str) -> None:
    ET.indent(root, space="  ")
    declaration_encoding = "utf-16" if encoding == "utf-16" else "utf-8"
    text = f'<?xml version="1.0" encoding="{declaration_encoding}"?>\n' + ET.tostring(root, encoding="unicode")
    write_text_preserve_encoding(path, text, encoding)


def resolve_same_package_overrides(
    output: Path,
    final_root: ET.Element,
    file_sources: dict[str, tuple[str, bool, int]],
    override_winners: dict[frozenset[str], str],
) -> tuple[list[tuple[str, str, str, str]], set[tuple[str, str]]]:
    supported = {"item", "afflictions", "randomevents", "particles"}
    documents: dict[Path, dict] = {}
    occurrences: dict[tuple[str, str, str], list[dict]] = {}

    for node in list(final_root):
        file_value = node.attrib.get("file")
        if not file_value or node.tag.casefold() not in supported:
            continue
        relative = normalized_filelist_relative(file_value)
        if relative is None:
            continue
        source_info = file_sources.get(relative.casefold())
        if source_info is None:
            continue

        path = output / Path(relative)
        if not path.is_file():
            continue
        try:
            text, encoding = read_text_preserve_encoding(path)
            parser = ET.XMLParser(target=ET.TreeBuilder(insert_comments=True))
            root = ET.fromstring(text, parser=parser)
        except (UnicodeError, ET.ParseError):
            continue

        parent_map = {child: parent for parent in root.iter() for child in list(parent)}
        doc = {"root": root, "encoding": encoding, "parent_map": parent_map, "modified": False}
        documents[path] = doc

        source_name, is_custom, priority = source_info
        for kind, identifier, overriding, element in collect_override_prefabs(node.tag, root):
            key = (node.tag.casefold(), kind, identifier)
            occurrences.setdefault(key, []).append({
                "source": source_name,
                "custom": is_custom,
                "priority": priority,
                "overriding": overriding,
                "element": element,
                "path": path,
            })

    resolved: list[tuple[str, str, str, str]] = []
    implicit_pairs: set[tuple[str, str]] = set()
    custom_conflicts: list[str] = []

    for (content_type, kind, identifier), entries in occurrences.items():
        overrides = [entry for entry in entries if entry["overriding"]]
        sources = {entry["source"] for entry in overrides}
        if len(sources) < 2:
            continue

        custom_sources = {entry["source"] for entry in overrides if entry["custom"]}
        if len(custom_sources) > 1:
            custom_conflicts.append(
                f"{content_type}/{kind} '{identifier}': " + ", ".join(sorted(custom_sources))
            )
            continue

        used_implicit = False
        if custom_sources:
            winner = next(iter(custom_sources))
        else:
            # Попарное применение правил override_winners (корректно работает и для 3+ модов)
            losers: set[str] = set()
            source_list = sorted(sources)
            for i, left in enumerate(source_list):
                for right in source_list[i + 1:]:
                    rule_winner = override_winners.get(frozenset((left.casefold(), right.casefold())))
                    if rule_winner == left.casefold():
                        losers.add(right)
                    elif rule_winner == right.casefold():
                        losers.add(left)

            candidates = [s for s in source_list if s not in losers]
            if not candidates:
                fail(
                    f"Циклическое правило override_winners для {content_type}/{kind} '{identifier}': "
                    + ", ".join(source_list)
                )
            if len(candidates) == 1:
                winner = candidates[0]
            else:
                candidate_entries = [entry for entry in overrides if entry["source"] in candidates]
                winner_entry = min(candidate_entries, key=lambda entry: entry["priority"])
                winner = winner_entry["source"]
                used_implicit = True

        winner_entries = [entry for entry in overrides if entry["source"] == winner]
        for entry in winner_entries:
            variant_of = entry["element"].attrib.get("variantof", "").strip().casefold()
            if variant_of == identifier:
                fail(
                    f"Нельзя безопасно объединить override '{identifier}': победитель '{winner}' "
                    "наследуется от предыдущего override через variantof. Оставь эти моды отдельными пакетами "
                    "или сделай специальный совместимый XML-патч."
                )

        for entry in overrides:
            if entry["source"] == winner:
                continue
            doc = documents[entry["path"]]
            parent = doc["parent_map"].get(entry["element"])
            if parent is None:
                continue
            parent.remove(entry["element"])
            doc["modified"] = True
            resolved.append((winner, entry["source"], content_type, identifier))
            if used_implicit:
                pair_key = frozenset((winner.casefold(), entry["source"].casefold()))
                if pair_key not in override_winners:
                    implicit_pairs.add((winner, entry["source"]))

    if custom_conflicts:
        print("\nКонфликт между несколькими Custom XML override:")
        for conflict in custom_conflicts:
            print(f"  - {conflict}")
        fail("Сборщик не будет сам выбирать победителя между двумя твоими Custom-патчами")

    for path, doc in documents.items():
        if doc["modified"]:
            write_modified_xml(path, doc["root"], doc["encoding"])

    return resolved, implicit_pairs


def parse_override_winners(config: dict, known_sources: set[str]) -> dict[frozenset[str], str]:
    raw_rules = config.get("override_winners", [])
    if not isinstance(raw_rules, list):
        fail("override_winners в mods.json должен быть списком")

    known = {source.casefold(): source for source in known_sources}
    rules: dict[frozenset[str], str] = {}
    for rule in raw_rules:
        if not isinstance(rule, dict):
            fail("Каждый override_winners должен содержать winner и loser")
        winner = str(rule.get("winner", "")).strip()
        loser = str(rule.get("loser", "")).strip()
        if not winner or not loser or winner.casefold() == loser.casefold():
            fail("Каждый override_winners должен содержать разные winner и loser")
        if winner.casefold() not in known:
            fail(f"override_winners: неизвестный winner '{winner}'")
        if loser.casefold() not in known:
            fail(f"override_winners: неизвестный loser '{loser}'")
        key = frozenset((winner.casefold(), loser.casefold()))
        previous = rules.get(key)
        if previous is not None and previous != winner.casefold():
            fail(f"override_winners: противоречивые правила для '{winner}' и '{loser}'")
        rules[key] = winner.casefold()
    return rules


def save_filelist(root: ET.Element, destination: Path) -> None:
    ET.indent(root, space="  ")
    data = ET.tostring(root, encoding="utf-8", xml_declaration=True)
    destination.write_bytes(codecs.BOM_UTF8 + data)


def report_existing_pack_drift(output: Path) -> None:
    existing_pack = BASE_DIR.parent / output.name
    if not existing_pack.is_dir():
        return

    def files(root: Path) -> dict[str, Path]:
        return {
            path.relative_to(root).as_posix(): path
            for path in root.rglob("*")
            if path.is_file()
        }

    built_files = files(output)
    existing_files = files(existing_pack)
    added = sorted(set(built_files) - set(existing_files), key=str.casefold)
    removed = sorted(set(existing_files) - set(built_files), key=str.casefold)
    changed: list[str] = []

    for relative in sorted(set(built_files) & set(existing_files), key=str.casefold):
        built = built_files[relative]
        existing = existing_files[relative]
        if built.stat().st_size != existing.stat().st_size or built.read_bytes() != existing.read_bytes():
            changed.append(relative)

    if not added and not removed and not changed:
        print("Current Pack: совпадает с результатом Builder.")
        return

    print("\nWARNING: текущий Void traitor pack отличается от результата Builder:")
    for label, paths in (("будут добавлены", added), ("будут удалены", removed), ("будут изменены", changed)):
        if not paths:
            continue
        print(f"  {label}: {len(paths)}")
        for relative in paths[:30]:
            print(f"    - {relative}")
        if len(paths) > 30:
            print(f"    ... и ещё {len(paths) - 30}")
    print("Проверь этот список перед заменой текущего Pack содержимым Build.")


def main() -> None:
    config = load_config()
    workshop_root = workshop_root_from_config(config)
    if not workshop_root.is_dir():
        fail(f"Не найдена папка WorkshopMods: {workshop_root}")

    custom_filelist = CUSTOM_DIR / "filelist.xml"
    if not custom_filelist.is_file():
        fail("Не найден Custom/filelist.xml")

    output_name = str(config.get("output_folder", "")).strip()
    if not output_name:
        fail("В mods.json не задан output_folder")

    output = BUILD_DIR / output_name
    if output.exists():
        shutil.rmtree(output)
    output.mkdir(parents=True)

    # Custom is the source of truth for the user's own files.
    for child in CUSTOM_DIR.iterdir():
        if child.name.lower() == "filelist.xml":
            continue
        target = output / child.name
        if child.is_dir():
            shutil.copytree(child, target, dirs_exist_ok=True)
        else:
            shutil.copy2(child, target)

    # This file is generated below. Never keep a stale Custom copy when the
    # bundled Lua set changes or becomes empty.
    generated_loader = output / "Lua" / "Autorun" / "__vtpack_bundled_loader.lua"
    if generated_loader.exists():
        generated_loader.unlink()

    try:
        custom_root = ET.parse(custom_filelist).getroot()
        final_root = ET.Element(custom_root.tag, dict(custom_root.attrib))
    except ET.ParseError as exc:
        fail(f"Ошибка в Custom/filelist.xml: {exc}")

    print(f"Workshop: {workshop_root}")
    print(f"Output:   {output}")
    print()

    mods = config.get("mods")
    if not isinstance(mods, list):
        fail("mods в mods.json должен быть списком")

    prepared_mods = []
    source_origins: dict[str, str] = {}
    named_moddirs: dict[str, str] = {}
    excludes_by_target: dict[str, set[str]] = {}
    file_sources: dict[str, tuple[str, bool, int]] = {}
    for mod in mods:
        workshop_id = str(mod.get("workshop_id", "")).strip()
        target_folder = str(mod.get("target_folder", "")).strip()
        expected_name = str(mod.get("package_name", "")).strip()
        if not workshop_id or not target_folder:
            fail("У каждого мода должны быть workshop_id и target_folder")

        excludes_by_target[target_folder.casefold()] = normalize_excludes(mod.get("exclude"), target_folder)

        source, origin = resolve_mod_source(workshop_root, workshop_id, target_folder)
        source_origins[target_folder] = origin
        source_filelist = source / "filelist.xml"

        check_unsupported_code_mod(source, target_folder)

        try:
            source_root = ET.parse(source_filelist).getroot()
        except ET.ParseError as exc:
            fail(f"{target_folder}: ошибка в исходном filelist.xml: {exc}")

        source_name = source_root.attrib.get("name", "").strip()
        prepared_mods.append((workshop_id, target_folder, expected_name, source, source_root, source_name))

        for alias in (workshop_id, expected_name, source_name, *mod.get("aliases", [])):
            key = alias.strip().casefold()
            if not key:
                continue
            existing = named_moddirs.get(key)
            if existing is not None and existing != target_folder:
                fail(f"Одинаковое имя/ID мода '{alias}' ведёт в разные target_folder")
            named_moddirs[key] = target_folder

    source_broken = collect_source_broken_references(prepared_mods, named_moddirs)

    bundled_workshop_ids = {workshop_id for workshop_id, *_ in prepared_mods}
    excluded_dependency_ids = {str(v).strip() for v in config.get("exclude_dependency_ids", [])}
    suppressed_dep_ids = excluded_dependency_ids | bundled_workshop_ids
    seen_dependencies: set[tuple[str, str]] = set()
    excluded_counts: dict[str, int] = {}

    for mod_priority, (workshop_id, target_folder, expected_name, source, source_root, source_name) in enumerate(prepared_mods):
        if expected_name and source_name and source_name.casefold() != expected_name.casefold():
            print(f"WARNING: {target_folder}: package name '{source_name}' вместо ожидаемого '{expected_name}'")

        destination = output / target_folder
        excludes = excludes_by_target.get(target_folder.casefold(), set())
        excluded_counts[target_folder] = copy_package(source, destination, excludes)
        rewrite_moddir_references(destination, target_folder, named_moddirs)

        for child in list(source_root):
            if child.tag.casefold() == "dependency":
                raw_ids = child.get("ids", "")
                if raw_ids.strip():
                    kept_ids = [
                        dep_id.strip()
                        for dep_id in raw_ids.split(",")
                        if dep_id.strip() and dep_id.strip() not in suppressed_dep_ids
                    ]
                    if not kept_ids:
                        continue
                    imported_dep = copy.deepcopy(child)
                    imported_dep.set("ids", ",".join(kept_ids))
                else:
                    dep_name = child.get("name", "").strip().casefold()
                    if dep_name and dep_name in named_moddirs:
                        continue
                    imported_dep = copy.deepcopy(child)

                dep_key = (
                    imported_dep.get("name", "").strip().casefold(),
                    imported_dep.get("ids", "").strip().casefold(),
                )
                if dep_key in seen_dependencies:
                    continue
                seen_dependencies.add(dep_key)
                final_root.append(imported_dep)
                continue

            relative = normalized_filelist_relative(child.attrib.get("file", ""))
            if relative is not None and is_excluded(Path(relative), excludes):
                continue

            imported = copy.deepcopy(child)
            rewrite_node_paths(imported, target_folder, named_moddirs)
            final_root.append(imported)
            file_value = imported.attrib.get("file")
            if file_value:
                relative = normalized_filelist_relative(file_value)
                if relative is not None:
                    file_sources[relative.casefold()] = (target_folder, False, mod_priority)

    # Overrides are applied BEFORE collecting/guarding Lua autoruns so overridden
    # Lua files keep the bundled autorun guard and new Lua overrides get loaded.
    if OVERRIDES_DIR.is_dir():
        for child in OVERRIDES_DIR.iterdir():
            if child.name.startswith("_") or child.name.casefold() == "filelist.xml":
                continue
            target = output / child.name
            if child.is_dir():
                shutil.copytree(child, target, dirs_exist_ok=True)
                for override_file in child.rglob("*"):
                    if override_file.is_file():
                        rewrite_moddir_file(
                            target / override_file.relative_to(child),
                            child.name,
                            named_moddirs,
                        )
            else:
                shutil.copy2(child, target)
                rewrite_moddir_file(target, None, named_moddirs)

    bundled_autoruns: list[tuple[str, str]] = []
    bundled_lua_folders: list[str] = []
    for workshop_id, target_folder, *_ in prepared_mods:
        destination = output / target_folder
        autoruns, has_lua = collect_lua_autoruns(destination, target_folder)
        for _, relative_script in autoruns:
            guard_bundled_autorun(destination / relative_script, target_folder, relative_script)
        bundled_autoruns.extend(autoruns)
        if has_lua:
            bundled_lua_folders.append(target_folder)
        origin_tag = ", LocalWorkshop" if source_origins.get(target_folder) == "local" else ""
        suffix = f", Lua autorun: {len(autoruns)}" if autoruns else ""
        excluded_files = excluded_counts.get(target_folder, 0)
        excluded_suffix = f", excluded files: {excluded_files}" if excluded_files else ""
        print(f"OK: {target_folder} [{workshop_id}{origin_tag}]{suffix}{excluded_suffix}")

    lua_order = config.get("lua_order", [])
    if not isinstance(lua_order, list):
        fail("lua_order в mods.json должен быть списком")
    all_target_folders = {target_folder for _, target_folder, *_ in prepared_mods}
    bundled_autoruns, bundled_lua_folders = order_bundled_lua(
        bundled_autoruns, bundled_lua_folders, lua_order, all_target_folders
    )
    generate_lua_loader(output, bundled_autoruns, bundled_lua_folders)

    # Keep the same load principle as the current pack: bundled Workshop content
    # first, the user's own entries/fixes after it so they can override it.
    for child in list(custom_root):
        imported = copy.deepcopy(child)
        final_root.append(imported)
        file_value = imported.attrib.get("file")
        if file_value:
            relative = normalized_filelist_relative(file_value)
            if relative is not None:
                file_sources[relative.casefold()] = (source_name_from_relative(relative), True, -1)

    override_winners = parse_override_winners(
        config, {source_info[0] for source_info in file_sources.values()}
    )
    resolved_overrides, implicit_pairs = resolve_same_package_overrides(
        output, final_root, file_sources, override_winners
    )
    if resolved_overrides:
        pairs: dict[tuple[str, str], list[str]] = {}
        for winner, loser, content_type, identifier in resolved_overrides:
            pairs.setdefault((winner, loser), []).append(f"{content_type}:{identifier}")
        print("\nРазрешены XML override-конфликты внутри общего пакета:")
        for (winner, loser), identifiers in pairs.items():
            preview = ", ".join(identifiers[:8])
            suffix = f" ... +{len(identifiers) - 8}" if len(identifiers) > 8 else ""
            marker = " [неявно по порядку mods.json!]" if (winner, loser) in implicit_pairs else ""
            print(f"  - {winner} > {loser}{marker}: {preview}{suffix}")

    normalize_filelist_case(final_root, output)
    save_filelist(final_root, output / "filelist.xml")

    missing_filelist = validate_filelist(final_root, output)
    if missing_filelist:
        print("\nВ filelist.xml отсутствуют файлы:")
        for value in missing_filelist:
            print(f"  - {value}")
        fail("Сборка остановлена из-за отсутствующих файлов в filelist.xml")

    external_moddirs = {value.strip().casefold() for value in config.get("external_moddirs", [])}
    missing_xml, inherited_xml = validate_xml_moddir_references(output, source_broken, external_moddirs)
    if inherited_xml:
        print("\nWARNING: В исходных Workshop-модах уже есть ссылки на отсутствующие пути:")
        for xml_path, value in inherited_xml[:50]:
            print(f"  - {xml_path}: {value}")
        if len(inherited_xml) > 50:
            print(f"  ... и ещё {len(inherited_xml) - 50}")
        print("Эти ссылки не созданы сборщиком; сборка будет продолжена.")

    if missing_xml:
        print("\nНайдены битые ссылки %ModDir% или необъявленные внешние %ModDir:ID%:")
        for xml_path, value in missing_xml[:50]:
            print(f"  - {xml_path}: {value}")
        if len(missing_xml) > 50:
            print(f"  ... и ещё {len(missing_xml) - 50}")
        fail("Сборка остановлена: ссылка сломана после сборки или находится в Custom/Overrides")

    report_existing_pack_drift(output)

    print(f"\nГОТОВО: {output}")
    print(f"Bundled Lua autorun: {len(bundled_autoruns)}")


if __name__ == "__main__":
    main()