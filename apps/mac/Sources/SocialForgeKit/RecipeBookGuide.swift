import Foundation

// Help › ComfyUI Recipe Book: how to make a ComfyUI machine serve recipes to SocialForge.
// One Markdown document for people and for an AI agent on that machine: the setup steps, the
// extension's code, and the index and chain formats. Filled in with the ComfyUI address set in
// Settings, so nothing about anyone's machine is in the app or the repository.

public enum RecipeBookGuide {
    public static let filename = "SocialForge ComfyUI Recipe Book.md"
    public static let placeholderHost = "http://<your-comfyui-host>:8188"

    /// The extension's Python source (comfyui/server/socialforge_recipes/__init__.py).
    public static var extensionSource: String { RecipeServerSource.python }

    /// The ComfyUI base address to write into the guide: the one set in Settings, or a placeholder.
    public static func base(_ comfyURL: String?) -> String {
        let text = (comfyURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: text), let scheme = url.scheme, ["http", "https"].contains(scheme), url.host != nil else { return placeholderHost }
        return text.hasSuffix("/") ? String(text.dropLast()) : text
    }

    public static func indexURL(_ comfyURL: String?) -> String { base(comfyURL) + "/recipes/index" }

    public static func markdown(comfyURL: String?) -> String {
        let index = indexURL(comfyURL)
        return """
        # SocialForge ComfyUI Recipe Book

        SocialForge ships no ComfyUI recipes. Your ComfyUI machine keeps them and serves them as a
        **recipe book** at one address:

            \(index)

        SocialForge loads every recipe from there (AI Studio › Recipes › recipe index URL), keeps an
        offline copy, and fetches again every five minutes or on **Reload**. Edit a recipe on the server
        and SocialForge picks it up; your recipes and LoRA names never leave your network.

        ## Set it up with an AI agent

        Give everything in the box below to Claude Code (or another coding agent) running **on the
        ComfyUI machine**:

        ````markdown
        \(agentPrompt(index: index))
        ````

        ## Or set it up by hand

        1. Copy the code at the end of this document into `ComfyUI/custom_nodes/socialforge_recipes/__init__.py`.
        2. Point it at your recipes: set `SOCIALFORGE_RECIPES=/path/to/recipes` where ComfyUI starts, or put the
           recipe `*.json` files (and an optional `loras.json`) in `custom_nodes/socialforge_recipes/recipes/`.
        3. Restart ComfyUI and open \(index) in a browser: you should see JSON listing your recipes.
        4. In SocialForge: AI Studio › Recipes › ⋯ › **Use This ComfyUI Server**, or paste the address and click **Load**.

        No ComfyUI extension? Run `python3 __init__.py /path/to/recipes > index.json` with the same file and put
        `index.json` on any web host; its URL works the same way.

        ## The recipe index

        ```json
        {
          "version": 1,
          "recipes": [ { "name": "generate-x", "inputs": {}, "graph": {} }, "more/video-x-image.json" ],
          "loras": { "some-style.safetensors": "klein9b" },
          "chains": [ { "name": "Two Clips", "prompt": "", "steps": [] } ]
        }
        ```

        | Recipe field | Meaning |
        |---|---|
        | `name` | `<category>-<model>`, like `generate-klein` or `video-ltx-image`. Categories: generate, edit, img2img, extract, remove, upscale, video, music. |
        | `graph` | The ComfyUI API-format prompt. |
        | `inputs` | name → `type` (`string`, `int`, `float`, `seed`), `default` or `required`, and `to`: the `[node, input]` pairs it sets. |
        | `images` / `audio` | `to`: where an uploaded image or audio file goes. `images.extra` (`flux` or `moss`) allows reference images. |
        | `lora` | `family` accepted and `after`: the node user LoRAs chain after. |

        ## Chains

        A chain runs steps in order, each using a file an earlier step made, and can end in a post:
        text to image → image to video → last frame → image to video → join → create post. Build them in
        AI Studio › Chains, or share them in the index's `chains`.

        ```json
        {
          "name": "Two Clips",
          "prompt": "a lighthouse at dusk, slow push in",
          "steps": [
            { "do": "recipe", "recipe": "generate-klein", "values": { "prompt": "{{prompt}}" }, "input": "none" },
            { "do": "recipe", "recipe": "video-ltx-image", "values": { "prompt": "{{prompt}}" }, "input": "previous" },
            { "do": "last_frame", "input": "previous" },
            { "do": "recipe", "recipe": "video-ltx-image", "values": { "prompt": "{{prompt}}, the camera keeps moving" }, "input": "previous" },
            { "do": "join_videos", "input": "none" },
            { "do": "create_post", "input": "previous",
              "post": { "platforms": ["tiktok", "youtube"], "title": "{{prompt}}", "text": "", "ai_copy": true, "status": "needsReview" } }
          ]
        }
        ```

        | Step | Meaning |
        |---|---|
        | `recipe` | Runs a recipe on ComfyUI: `recipe`, `values` (`{{prompt}}` is the chain's prompt), `loras`. |
        | `last_frame`, `first_frame` | Saves a frame of the video as a PNG, on the Mac. |
        | `join_videos` | Joins every earlier video step, in order, into one MP4, on the Mac. |
        | `create_post` | Makes a post with the file in Composer, one version per platform, in Needs Review (or Draft). It is published only after you approve it. |
        | `wait` | Pauses the run until you click Continue or Rerun Last Step (which runs the step above again and pauses again). `note` says what to check. |
        | `input` | `previous`, `start` (a file chosen when the chain runs), `step:N`, or `none`. |

        ## The extension: `custom_nodes/socialforge_recipes/__init__.py`

        ```python
        \(extensionSource)
        ```

        """
    }

    /// The instructions for an agent on the ComfyUI machine.
    public static func agentPrompt(index: String) -> String {
        """
        Set up a "recipe book" endpoint on this ComfyUI machine for the SocialForge Mac app.

        Goal: GET \(index) returns every ComfyUI recipe on this machine as one JSON index:
        {"version": 1, "recipes": [ ...each recipe file's JSON... ], "loras": {"<lora file>": "<family>"}, "chains": [ ... ]}
        SocialForge loads it from that URL and ships no recipes of its own, so this machine is the single source of truth.

        Steps:
        1. Find the ComfyUI install that serves that address and its custom_nodes folder.
        2. Create custom_nodes/socialforge_recipes/__init__.py with exactly the code in the section
           "The extension" of this document.
        3. Point it at the recipes: set the environment variable SOCIALFORGE_RECIPES to the folder that holds the
           recipe *.json files (or a comfy-recipes checkout with recipes/*.json beside loras.json), in whatever
           starts ComfyUI (launcher script, .bat, or service). With no such folder, create
           custom_nodes/socialforge_recipes/recipes/ and put the recipe files (and loras.json, if any) there.
           Shared chains, optional, go in a chains/ folder (one chain per .json) or chains.json beside the recipes.
        4. Restart ComfyUI and check the startup log shows no import error for socialforge_recipes.
        5. Verify: GET /recipes/index answers 200 with JSON; report the recipe count, the LoRA count, and any
           "problems" entry; every recipe has "name" and "graph". Other routes (like /recipes/lora_families,
           if present) still answer as before.
        6. Keep it on the local network, and do not copy the recipes or loras.json anywhere else: they are private.
           Report what you changed, where, and the verification results.
        """
    }
}
