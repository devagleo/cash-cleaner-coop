# Cash Cleaner Co-op

Online co-op for **Cash Cleaner Simulator**. One player hosts their save, friends join it, and everyone works in the
same world: carry and wash money together, run the machines, take orders, and share one account.

Version 1.2.0. Unofficial fan mod, not affiliated with the game's developers. Back up your saves before playing
(see [Saves](#saves)).

## Quick start

1. Every player installs the mod (see [Installation](#installation)).
2. The host starts the game from Steam and loads a save.
3. The host invites friends from the Steam overlay: **Shift+Tab → Friends → right-click a friend → Invite to Game**.
4. Friends accept the invitation in Steam. Their game joins the host from the main menu.

## What is shared

- **The world.** The host's save is the world. Everything players pick up, carry, drop or throw (money, bundles,
  bags, boxes, carts, tools) moves for everyone, and money piles keep their bills.
- **Machines.** Washers, dryers, money counters, the big washer, the furnace, conveyors, pneumatic mail and the UV
  lamp run on the host. Every player sees them work and can press their buttons.
- **Storage.** Containers show what is inside them. Each player's bag works and keeps its own items.
- **Progress.** Money, crypto, reputation and level, story progress, the time of day, quests and darknet orders.
- **The phone.** Notifications, client chats, the shop and the scanner. Purchases are paid from the shared account
  and delivered to everyone.
- **Sounds and players.** Sounds of falling objects and machines are heard by everyone, and each player sees simple
  figures of the others.
- **Players.** Up to 4 players (tested with 3). Steam invitations work without opening ports.

## Requirements

- Cash Cleaner Simulator on Steam (Windows). Tested with game version **1.7.5.1419**; a game update can break the mod.
- [UE4SS](https://github.com/UE4SS-RE/RE-UE4SS) **v3.0.1** (beta build, Git SHA 83330635). It is included in the
  "with UE4SS" download.
- Every player needs the same game version and the same version of this mod.
- The Steam overlay must be on, for invitations.

## Installation

1. **Open the game's folder.** In Steam, right-click Cash Cleaner Simulator, then choose **Manage → Browse local
   files**. This folder holds `CashCleanerSimulator.exe` and a `CashCleanerSimulator` folder.
2. **Pick a download** from [Releases on GitHub](https://github.com/devagleo/cash-cleaner-coop/releases/latest).
   - `CashCleanerCoop-1.2.0-with-UE4SS.zip` if you have no other UE4SS mods. It contains UE4SS as the mod was
     tested with it.
   - `CashCleanerCoop-1.2.0.zip` if UE4SS is already installed for this game.
3. **Extract the archive into the game's folder.** It contains a `CashCleanerSimulator` folder that merges into the
   game's own. Allow replacing files if asked.
4. **Check the install.** These must exist in the game's folder:
   - `CashCleanerSimulator\Binaries\Win64\dwmapi.dll` and the `ue4ss` folder next to it;
   - `CashCleanerSimulator\Binaries\Win64\ue4ss\Mods\CashCleanerCoop\enabled.txt`.

The mod adds files only and changes none of the game's files. The same install works for hosting and for joining.

## Settings

The settings are in `CashCleanerSimulator\Binaries\Win64\ue4ss\Mods\CashCleanerCoop\Scripts\config.lua`. Most players
never need to change them. To edit the file, open it in Notepad and keep the quotes and commas as they are.

| Setting | Meaning |
| --- | --- |
| `Host = true` (default) | Loading a save opens that world to friends and makes a Steam lobby. |
| `Host = false` | Your saves load for solo play only, with no lobby. |
| `HostAddress` | Used only for a [direct connection](#direct-connection-without-steam). |
| `JoinKey` | Used only for a [direct connection](#direct-connection-without-steam). |

Invitations to join a friend are accepted with either `Host` setting.

## Playing with Steam invitations

**The host:**

1. Starts the game from Steam as usual and loads a save. A few seconds later the mod makes a Steam lobby.
2. Opens the Steam overlay (**Shift+Tab**), right-clicks a friend in **Friends**, and chooses **Invite to Game**.

**A guest:**

1. Accepts the invitation in Steam.
   - If the game is not running, Steam starts it, and the mod joins the host from the main menu.
   - If the game is running, the mod joins from the main menu. If you are in your own game, quit to the main menu
     first.
2. Appears next to the host.

To leave, quit to the main menu. When the host quits, everyone is disconnected.

## Direct connection (without Steam)

This is for advanced users. It has not been tested over the internet.

1. Both players add `-nosteam` to the game's launch options: in Steam, right-click the game, choose **Properties**,
   and find **Launch Options**. Steam invitations do not work in this mode.
2. The host opens UDP port 7777 on their router, or both players use a virtual LAN such as ZeroTier, Radmin VPN or
   Tailscale.
3. The guest sets `HostAddress = "<the host's IP address>"` in `config.lua`.
4. The host loads a save.
5. The guest presses **F8** (`JoinKey`) in the main menu.

## Saves

- The world is the host's save, and the host's game saves it as usual.
- While a guest is connected, the guest's game does not save, so the guest's own saves stay as they were.
- Back up your saves anyway. They are in `%LOCALAPPDATA%\CashCleanerSimulator\Saved\SaveGames`.

## Known issues

- A guest may sometimes see something out of sync. Leaving and joining again sends the whole world anew.
- The workbench is not shared yet, and neither are the tools used at it: the foam spray, the sponge, the film and the
  knife.
- A guest cannot pick up a money block wrapped in film.
- Guests do not hear the host picking up or throwing objects.
- Guests do not see water dripping from wet money.
- Rarely, a guest's game crashes while joining. Start it again and join again.
- If you have loaded one of your own saves since starting the game, restart the game before joining a friend: otherwise
  joining can hang on a black screen.

## Uninstall

Delete `CashCleanerSimulator\Binaries\Win64\ue4ss\Mods\CashCleanerCoop`. If you installed the "with UE4SS" download and
use no other UE4SS mods, also delete `dwmapi.dll` and the `ue4ss` folder in `CashCleanerSimulator\Binaries\Win64`.

## Troubleshooting

Report bugs and ask questions in [GitHub Issues](https://github.com/devagleo/cash-cleaner-coop/issues), or on the Cash
Cleaner Simulator Discord: the mod's post is in #modding, and you can message its author directly. Pull requests are
welcome.

When you report a bug, attach the logs from the host and from the guest. They are in
`CashCleanerSimulator\Binaries\Win64`:

| Log | What it records |
| --- | --- |
| `ue4ss\Mods\CashCleanerCoop\coop.log` | The mod's log. |
| `ue4ss\Mods\CashCleanerCoop\coopsteam\coopsteam.log` | The Steam invitation helper. |
| `ue4ss\UE4SS.log` | UE4SS. It starts over with every launch, so copy it right after a problem. |

Crash reports are in `%LOCALAPPDATA%\CashCleanerSimulator\Saved\Crashes`.

**The mod does not load.**
- Check that `enabled.txt` is in the mod's folder.
- Search `UE4SS.log` for `CashCleanerCoop`.

**An invitation does nothing.** Check that:
- both games were started from Steam, without `-nosteam`;
- the Steam overlay is on;
- the host has `Host = true` and a save loaded. Their `coop.log` says `Steam lobby made`.

**The antivirus warns about `coopsteam.exe`.** It is a small helper that reads the host's address from a Steam lobby
when a player accepts an invitation. Its source code, `coopsteam.cs`, is next to it. `build.ps1` builds it with the C#
compiler that comes with Windows.

## How it works

The host's game is the authority and runs the world. Guests see copies of the host's objects. The mod is a
[UE4SS](https://github.com/UE4SS-RE/RE-UE4SS) Lua mod: it turns on Unreal Engine's own replication for the game's
objects and sends what replication does not carry (looks, machine states, quests, the phone) as messages between the
players' games.

## Credits and license

- The mod: MIT License, see `LICENSE`.
- UE4SS by the UE4SS team: MIT License. It is included in the "with UE4SS" download as released.
- No game files are included.
