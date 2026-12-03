"""SocialForge recipe index for ComfyUI.

Adds GET /recipes/index to a ComfyUI server: every recipe file in a folder on that machine,
inlined into one JSON index, with the LoRA families from a loras.json beside them and any
shared chains. SocialForge (AI Studio > Recipes > recipe index URL) reads it, so the recipes
live on the server and are edited there; the app ships none.

Folder: $SOCIALFORGE_RECIPES, else a "recipes" folder inside this extension. It may hold the
recipe *.json files directly, or be a comfy-recipes checkout (recipes/*.json beside loras.json).
Chains: chains/*.json or chains.json in the same folder.

Without ComfyUI, the same file writes a static index for any web host:
    python3 __init__.py /path/to/recipes > index.json
"""

import json
import os
from pathlib import Path

HERE = Path(__file__).resolve().parent


def recipes_folder() -> Path:
    return Path(os.environ.get("SOCIALFORGE_RECIPES") or HERE / "recipes").expanduser()


def _read(path: Path):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


def build_index(folder: Path) -> dict:
    """The index SocialForge reads: {"version": 1, "recipes": [...], "loras": {...}, "chains": [...]}."""
    root = folder
    recipe_dir = folder / "recipes" if (folder / "recipes").is_dir() else folder
    recipes, problems = [], []
    for path in sorted(recipe_dir.glob("*.json")):
        if path.name in ("loras.json", "chains.json", "index.json"):
            continue
        value = _read(path)
        if isinstance(value, dict) and "graph" in value:
            value.setdefault("name", path.stem)
            recipes.append(value)
        else:
            problems.append(f"{path.name}: not a recipe")

    loras = {}
    for candidate in (root / "loras.json", recipe_dir / "loras.json"):
        value = _read(candidate) if candidate.exists() else None
        if isinstance(value, dict):
            # Either {"file": "family"} or comfy-recipes' {"loras": {"file": {"family": ...}}}.
            entries = value.get("loras", value)
            for name, info in entries.items():
                family = info.get("family") if isinstance(info, dict) else info
                if isinstance(family, str):
                    loras[name] = family
            break

    chains = []
    for path in sorted((root / "chains").glob("*.json")) if (root / "chains").is_dir() else []:
        value = _read(path)
        chains += value if isinstance(value, list) else [value] if isinstance(value, dict) else []
    value = _read(root / "chains.json") if (root / "chains.json").exists() else None
    if isinstance(value, dict):
        value = value.get("chains", [value])
    if isinstance(value, list):
        chains += value

    index = {"version": 1, "recipes": recipes, "loras": loras, "chains": chains}
    if problems:
        index["problems"] = problems
    return index


try:
    from aiohttp import web
    from server import PromptServer

    @PromptServer.instance.routes.get("/recipes/index")
    async def recipe_index(_request):
        folder = recipes_folder()
        if not folder.is_dir():
            return web.json_response({"error": f"no recipes folder at {folder}"}, status=404)
        return web.json_response(build_index(folder), headers={"Cache-Control": "no-store"})
except ImportError:  # run outside ComfyUI
    pass

NODE_CLASS_MAPPINGS = {}
NODE_DISPLAY_NAME_MAPPINGS = {}

if __name__ == "__main__":
    import sys

    folder = Path(sys.argv[1]) if len(sys.argv) > 1 else recipes_folder()
    json.dump(build_index(folder), sys.stdout, indent=1)
    sys.stdout.write("\n")
