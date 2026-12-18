# Roborock Vacuum (Local) — SmartThings Edge driver

A SmartThings Edge driver for Roborock robot vacuums, talking to the machine
**over the local network** with Roborock's own protocol on TCP 58867. The
Roborock cloud is used once, to read the device's local key, and never again.

Written against a **Roborock Qrevo MaxV** (`roborock.vacuum.a87`, firmware
02.34.04). Any Roborock whose account data reports `pv: "1.0"` speaks the same
protocol; see *Check your own device* below.

## The dock

Four things the dock can be told to do are offered on one row: empty the dust
bin, wash the mop, start drying and stop drying. Emptying and washing finish on
their own, so neither has a stop of its own; drying runs for hours, so that one
does.

| Action | Command |
|---|---|
| Empty the dust bin | `app_start_collect_dust` |
| Wash the mop | `app_start_wash` |
| Start drying | `app_set_dryer_status` `[{"status":1}]` |
| Stop drying | `app_set_dryer_status` `[{"status":0}]` |

Two rows above it only report. `Station` reads four flags in `get_status` in
order -- `dock_error_status`, `dust_collection_status`, `wash_status` and
`wash_phase`, `dry_status` -- because the vacuum does not report one dock state.
`Water` reads `water_box_status` and `water_shortage_status`, which are the
vacuum's own water box; the dock's clean and dirty tanks are not in the local
protocol at all, so they are not claimed here.

The vacuum accepts `[]`, `{}` and `null` alike for a command that takes no
parameters, measured against `get_status`, so the empty table Lua sends is fine.


## What it gives you

| Capability | What it does |
|---|---|
| `robotCleanerOperatingState` | Cleaning, paused, charging, heading for the dock — and **Start**, **Pause**, **Return to dock** |
| `battery` | Charge level |
| `filterState` | Filter life left, and a reset for when you change it |
| `roborockConsumables` | Main brush, side brush and sensor life, and one reset that takes the part |
| `roborockCleanMode` | Vacuum only · Vacuum and mop · Mop only · SmartPlan |
| `roborockSuction` | Quiet · Balanced · Turbo · Max · Max+ · SmartPlan |
| `roborockRoom` | Clean one room by name |
| `refresh` | Read the vacuum now |

The first three are **standard SmartThings capabilities**. The rest are custom:
nothing standard covers a side brush, and the standard cleaning-mode enum
(`auto`, `part`, `repeat`, `manual`, `stop`, `map`) does not describe what a
Roborock actually does.

## What it does not give you

**No map.** Two separate reasons, and either one is enough. The map arrives as
its own frame type encrypted with a nonce the device takes from the `security`
object in the request, and that object's endpoint is derived from the *cloud*
account key — asked for `get_map_v1` over a plain local connection the vacuum
returns a bare acknowledgement and nothing else. And SmartThings has no
capability for drawing a vacuum map anyway, so there would be nowhere to put it.

**No water flow or mop route.** The driver writes the fan, water and route
fields together (see below) but only exposes the fan. Water and route are
fine-tuning that rarely belongs in a routine.

**No dustbin-full signal.** It is not in the status the vacuum reports.

## Cleaning modes and suction

A cleaning mode is not a setting of its own. It is a particular triple of
fan power, water flow and mop route, written in one go:

    set_clean_motor_mode  [{"fan_power": N, "water_box_mode": N, "mop_mode": N}]

| Mode | `fan_power` | `water_box_mode` | `mop_mode` |
|---|---|---|---|
| Vacuum only | 102 | 200 (water off) | 300 |
| Vacuum and mop | 102 | 202 | 300 |
| Mop only | 105 (fan off) | 202 | 300 |
| Custom | 106 | 204 | 302 |
| SmartPlan | 110 | 209 | 306 |

Suction rides on the same command, so setting it means resending the other two
fields; the driver keeps the last reading to resend from, or turning the
suction up would quietly turn the water off.

**`110` is SmartPlan, not "max plus".** Max+ is `108`. Reading 110 as a suction
level is the easy mistake here, and it is wrong in a way that looks right.

| `fan_power` | | `water_box_mode` | | `mop_mode` | |
|---|---|---|---|---|---|
| 101 | quiet | 200 | off | 300 | standard |
| 102 | balanced | 201 | low | 301 | deep |
| 103 | turbo | 202 | medium | 302 | custom |
| 104 | max | 203 | high | 303 | deep+ |
| 105 / 109 | fan off | 204 | custom | 304 | fast |
| 106 | custom | 207 | custom flow | 306 | SmartPlan |
| 108 | max+ | 209 | SmartPlan | | |
| 110 | SmartPlan | 210 | smart water | | |

Reading the mode back is not a table lookup, because the vacuum will hold
combinations the Roborock app has no tab for — the water turned down inside a
vacuum-and-mop run, say. `src/modes.lua` asks what is true of the triple
instead, in an order that matters; `tests/modes_test.py` pins that order down.

## Rooms

Room cleaning works locally, but the room *list* is specific to one home and
has to be written down in two places, because SmartThings will not take it from
the device.

`get_room_mapping` answers over the local connection and returns, for each room
on the vacuum's map, its **segment number** and the room's id in the Roborock
account:

```
[[16, "10000001", 6], [17, "10000002", 10], ...]   # ids are per account
```

The segment number is what `app_segment_clean` takes, as
`[{"segments": [16]}]`. What the vacuum does not know is what the rooms are
*called*: the names are held in the Roborock account and never reach the
device, so they come from the same login that yields the local key.

Putting those together gives the table in `ROOM_SEGMENT` in `src/init.lua`.
**The one shipped here is for the home it was written in.** For another home:

1. Run the login script (*Setting it up* below) — it writes the room names
   alongside the devices.
2. Read `get_room_mapping` from the vacuum and match the ids.
3. Edit `ROOM_SEGMENT`, and recreate the capability's own list with the new
   names, since SmartThings takes the labels from the capability rather than
   from the device:

```sh
smartthings capabilities:create -n <namespace> -i roborockRoom.json
smartthings capabilities:presentation:create <id> --capability-version 1 -i roborockRoom-sunum.json
```

A capability can offer a *narrower* list at runtime (`supportedValues`), but
the labels themselves are fixed when it is created. That is the whole reason
the names are duplicated rather than read from the vacuum.

## A note on the device screen

SmartThings splits a device's controls into two cards: what can only be read,
and what can be acted on. A value and the button that resets it therefore
cannot share a row, and each custom capability prints its own name above every
entry it owns. Three consumables as three capabilities meant the screen said
*Roborock Main Brush* twice, once over the reading and once over the button.

So the three are one capability with three attributes, and the three reset
buttons are one `resetConsumable` that takes the part as its argument. Six
headings became two.

`filterState` manages a value and a reset icon on one row, but it is a
standard capability and the app draws it specially; a custom capability cannot
ask for the same treatment.

Whether a list is drawn as a dropdown or opens a page of its own is the app's
decision, not something the presentation asks for, and it goes by how many
options the *command* offers. Measured on this driver: 3 and 4 options drew a
dropdown, 6 options opened a page. So `Suction` offers five — SmartPlan is a
whole cleaning mode rather than a suction level, and belongs on the
`Cleaning mode` row anyway. It stays in the state list so the row still has a
label when the vacuum is in it. `Clean a room` opens a page because six rooms
is six rooms.

One more thing worth knowing: **an enum attribute with no value yet is not
drawn at all** — no control, just a dash. The room list looked broken for
exactly this reason. The driver seeds those attributes, and checks what they
hold rather than remembering that it has seeded once, because an event for a
capability the device's profile does not carry yet is dropped and a profile
change takes a moment to land.

## The protocol

Enough to re-derive this driver from scratch, because the published
descriptions of it disagree with each other.

### Frames, on TCP 58867

| Offset | Field | Width | Encoding |
|---|---|---|---|
| 0 | length | 4 | how many bytes follow |
| 4 | version | 3 | ASCII `1.0` |
| 7 | sequence | 4 | uint32 big-endian |
| 11 | random | 4 | uint32 big-endian |
| 15 | timestamp | 4 | uint32 big-endian |
| 19 | protocol | 2 | uint16 big-endian |
| 21 | payload length | 2 | uint16 big-endian — **absent when there is no payload** |
| 23 | payload | n | AES-128-ECB, PKCS#7 |
| 23+n | CRC-32 | 4 | over offsets 4 to 22+n, i.e. everything but the length and the CRC |

An empty frame is 21 bytes after the length, not 23: the length field is left
out rather than written as zero. Writing a zero there shifts every later byte
and the vacuum ignores the frame.

### The key

```
key = MD5( shuffled_timestamp + local_key + "TXdfu$jyZ#TZHsg4" )
```

where `shuffled_timestamp` is the timestamp as eight lowercase hex digits with
its characters reordered by the fixed permutation `5 6 3 7 1 2 0 4`
(zero-based). The key therefore changes with every frame, and a reply can only
be read with the timestamp it was sent with.

### The conversation

1. Connect.
2. Send **protocol 0** (hello) with no payload. The vacuum answers protocol 1.
3. Send **protocol 4** with the command. The vacuum answers protocol 5 — an
   empty acknowledgement — and then sends the real answer in a protocol 4
   frame of its own.

**Protocol 4, not 101.** 101 is the same RPC over the cloud's MQTT connection,
and it carries an extra `security` object built from cloud credentials. Sent
locally, a 101 frame produces no reply and no error: the vacuum simply ignores
it. This is the single most expensive thing to get wrong here.

### Payloads

The command is JSON inside JSON:

```json
{"dps":{"101":"{\"id\":12345,\"method\":\"get_status\",\"params\":[]}"},"t":1700000000}
```

The reply has the same shape under key `102`. **Match replies on the inner
`id`, not on the frame's sequence number** — the vacuum answers with a
sequence of its own and pushes unrelated status frames in between.

## Tests

`tests/frames_test.py` runs `src/roborock.lua` in a real Lua interpreter and
compares the frames it builds against ones built by `python-roborock`, byte for
byte: empty payloads, one block, many blocks, exactly on a block boundary, the
parser round trip, two frames and a partial one in a single read, the timestamp
shuffle and the CRC check value.

```sh
python -m pip install lupa pycryptodome python-roborock
python tests/frames_test.py
```

This catches the framing mistakes that are otherwise invisible — a driver that
builds a frame one byte wrong gets silence from the vacuum, not an error.

`tests/modes_test.py` runs `src/modes.lua` the same way and checks the mode
classifier: that every recipe classifies back to its own mode, that the triples
the vacuum actually reported land where they should, and that combinations the
Roborock app has no tab for still come out sensibly. 28 checks.

```sh
python tests/modes_test.py
```

## Setting it up

### 1. Get the local key

It is not shown anywhere in the Roborock app; it has to be read from the
account.

```python
from roborock.web_api import RoborockApiClient
client = RoborockApiClient("you@example.com")
await client.request_code_v4()          # a code arrives by email
user = await client.code_login_v4(code) # no password needed
home = await client.get_home_data_v3(user)
# each device has .name, .duid, .local_key and .pv
```

Use the **v4** calls. The older `request_code` / `code_login` do not send the
current user-agreement version with the request, and an account whose terms
have been updated since is rejected with code 3006 — reported as
*"User agreement must be accepted again - or you are attempting to use the Mi
Home app account"*, which sends you looking in the wrong place entirely.

The local key is 16 characters. **It changes if the vacuum is reset or
re-paired.**

### 2. Check your own device

`pv` must be `1.0`. `A01` is the washer/dryer family and `B01` is the newer
vacuum protocol; both encrypt differently and this driver will not talk to
them.

### 3. Add it

The vacuum is not discoverable — nothing it broadcasts carries the local key —
so *Scan for nearby devices* creates one device, and its IP address and local
key are typed into the device's settings afterwards. Give the vacuum a DHCP
reservation first; the driver finds it by address.

## Licence

MIT.
