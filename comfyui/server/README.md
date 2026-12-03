# Recipes and chains from a URL

In the app, **Help › ComfyUI Recipe Book Setup…** shows this setup with your ComfyUI address filled in,
copies a ready-made prompt for an AI agent on the ComfyUI machine, and saves the whole guide as Markdown.

SocialForge ships no ComfyUI recipes and no LoRA list. AI Studio › Recipes (and Settings › ComfyUI ›
Recipes) takes the URL of a **recipe index** and loads everything from it. The app keeps an offline
copy, and fetches again every five minutes or on **Reload**. Edit recipes on the server; you never
rebuild the app to change them.

## Serve recipes from your ComfyUI machine

1. Copy `socialforge_recipes/` into ComfyUI's `custom_nodes/` folder.
2. Put your recipe files in `custom_nodes/socialforge_recipes/recipes/`, or set
   `SOCIALFORGE_RECIPES=/path/to/folder` before starting ComfyUI. A comfy-recipes checkout works as is:
   `recipes/*.json` and a `loras.json` beside them.
3. Restart ComfyUI. In SocialForge, choose **⋯ › Use This ComfyUI Server**; the URL is
   `http://<comfyui-host>:8188/recipes/index`.

Your recipes and LoRA names stay on that machine. Nothing in this repository lists them.

## Or host a static file

`python3 socialforge_recipes/__init__.py /path/to/recipes > index.json` writes the same index.
Put it on any web host and enter its URL. A recipe index may also list recipe files by URL
(relative to the index), or be a bare JSON list of recipes, or a single recipe.

## The index

```json
{
  "version": 1,
  "recipes": [ { "name": "generate-x", "inputs": {}, "graph": {} }, "more/video-x-image.json" ],
  "loras": { "some-style.safetensors": "klein9b" },
  "chains": [ { "name": "Two Clips", "prompt": "", "steps": [] } ]
}
```

### Recipes

| Field | Meaning |
|---|---|
| `name` | `<category>-<model>`, like `generate-klein`, `video-ltx-image`. The category groups it in the app: generate, edit, img2img, extract, remove, upscale, video, music. |
| `graph` | ComfyUI API-format prompt. Node ids are private to the recipe. |
| `inputs` | name → `type` (`string`, `int`, `float`, `seed`), `default` or `required`, and `to`: the `[node, input]` pairs it sets. An unset seed is random. |
| `images` | `to`: where an uploaded image goes. `extra` (`flux` or `moss`): more images are allowed as references. |
| `audio` | `to`: where an uploaded audio file goes. |
| `lora` | `family` accepted, and `after`: user LoRAs are chained after this node. |
| `version` | Bumped when inputs or output meaning change. |

Which model a LoRA file suits comes from the server's `GET /recipes/lora_families` when it has one,
then from the index's `loras`.

### Chains

A chain runs steps in order, each taking a file an earlier step made, like an Automator workflow:
text to image → image to video → last frame → image to video → join. Build them in AI Studio ›
Chains, or share them in the index (they show as read-only until duplicated). Export Chain writes
the same format.

```json
{
  "name": "Two Clips",
  "prompt": "a lighthouse at dusk, slow push in",
  "steps": [
    { "do": "recipe", "recipe": "generate-klein", "values": { "prompt": "{{prompt}}" }, "input": "none" },
    { "do": "recipe", "recipe": "video-ltx-image", "values": { "prompt": "{{prompt}}" }, "input": "previous" },
    { "do": "last_frame", "input": "previous" },
    { "do": "recipe", "recipe": "video-ltx-image", "values": { "prompt": "{{prompt}}, the camera keeps moving" }, "input": "previous" },
    { "do": "join_videos", "input": "none" }
  ]
}
```

| Step field | Meaning |
|---|---|
| `do` | `recipe` (runs on ComfyUI), or on the Mac: `last_frame`, `first_frame`, `join_videos` (every earlier video step, in order, into one MP4), `create_post`, `wait` (pauses until you click Continue or Rerun Last Step; an optional `note` says what to check). |
| `post` | For `create_post`: `platforms`, `title`, `text` (`{{prompt}}` works), `ai_copy`, and `status` (`needsReview` or `draft`). The post goes through Composer's checks and waits for your approval; a chain never publishes on its own. |
| `recipe`, `values`, `loras` | For `recipe`: its name, input values (`{{prompt}}` is the chain's prompt), and `[{"name": "file.safetensors", "strength": 0.8}]`. |
| `input` | Where the step's file comes from: `previous`, `start` (a file chosen when the chain runs), `step:N` (step N's result, 1-based), or `none`. |

The app checks a chain before it runs. For example, a video can't feed an image step without a Last
Frame step between them.
