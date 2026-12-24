<p align="center"><img src="art/icon-400.png" width="128" alt="RaidFrameDirection icon"></p>

# RaidFrameDirection

Choose which way Blizzard's raid and party frames grow in WoW Forever.

Blizzard's raid frames always grow left to right and top to bottom. RaidFrameDirection lets you flip either direction:

- **Horizontal:** left to right, or right to left
- **Vertical:** top to bottom, or bottom to top

Group 1 stays where you place the raid frames in Edit Mode, and everything else grows away from it. Put group 1 next to your character, choose "Right to left", and the raid extends left without ever covering your character.

This works with Blizzard's own frames, so your Edit Mode settings (groups or combined, horizontal or vertical groups, sizes) still apply.

## Usage

Open the options with `/rfd`, or go to Options → AddOns → RaidFrameDirection.

| Command | Effect |
| --- | --- |
| `/rfd` | Open the options |
| `/rfd ltr` / `/rfd rtl` | Grow left to right / right to left |
| `/rfd ttb` / `/rfd btt` | Grow top to bottom / bottom to top |
| `/rfd reset` | Back to Blizzard's default |
| `/rfd status` | Show the current setting |

## Notes

- Raid frames can't be moved during combat. If the raid changes mid-fight, Blizzard's layout shows until combat ends, then the direction is applied again.
- Addons that also reposition Blizzard's raid frames may conflict.

## Releasing

Each push to `main` releases a new version through GitHub Actions: the patch number goes up by one. Put `[minor]` or `[major]` in the commit message for a bigger bump, or `[skip release]` for none. Builds go to GitHub Releases, and to CurseForge once the `CF_API_KEY` secret and the TOC's `X-Curse-Project-ID` are set.
