# -*- coding: utf-8 -*-
"""Offline checks for src/modes.lua.

Runs the driver's own Lua, in a real Lua interpreter, against the values the
vacuum actually reported. The classifier has an order to it that is easy to get
subtly wrong, and wrong there means the app shows a mode the vacuum is not in.

    python -m pip install lupa
    python tests/modes_test.py
"""
import io
import os
import sys

from lupa import LuaRuntime

KOK = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# The path holds non-ASCII characters, so the module is handed to Lua as source
# text rather than found through package.path.
L = LuaRuntime(encoding=None, unpack_returned_tuples=False)
_yukle = L.eval(b"function(s, n) return assert(load(s, n))() end")
modes = _yukle(io.open(os.path.join(KOK, "src", "modes.lua"), "rb").read(), b"modes")


# The table is built on the Lua side. Handing lupa a table whose keys were
# written as Python keyword arguments leaves the fields unreachable from Lua
# under encoding=None, and the classifier then sees nothing but nils.
_siniflandir = L.eval(b"""function(m)
    return function(fan, water, route)
        return m.clean_mode({ fan_power = fan, water_box_mode = water, mop_mode = route })
    end
end""")(modes)


def mod(fan, water, route):
    return _siniflandir(fan, water, route).decode()


def emis(fan):
    return modes.suction(fan).decode()


gecti = basarisiz = 0


def denetle(ad, alinan, beklenen):
    global gecti, basarisiz
    if alinan == beklenen:
        gecti += 1
        print("  GECTI  %-46s %s" % (ad, alinan))
    else:
        basarisiz += 1
        print("  KALDI  %-46s alinan %r, beklenen %r" % (ad, alinan, beklenen))


print("Her tarif kendi moduna geri cozulmeli")
for ad in ("vacuum", "vacAndMop", "mop", "smartPlan"):
    t = modes.CLEAN_MODE[ad.encode()]
    denetle(ad + " gidis-donus",
            mod(t[b"fan_power"], t[b"water_box_mode"], t[b"mop_mode"]), ad)

print("\nCihazin gercekten bildirdigi degerler")
denetle("110/202/306 (18 Aralik 01:05 okundu)", mod(110, 202, 306), "smartPlan")
denetle("102/200/300 (yazma denemesinde ayarlandi)", mod(102, 200, 300), "vacuum")
denetle("106/204/302 (00:20'de okundu)", mod(106, 204, 302), "custom")

print("\nUygulamanin bir sekmesi olmayan birlesimler")
denetle("su kisilmis supur+paspas", mod(101, 201, 300), "vacAndMop")
denetle("sadece paspas, fan kapali", mod(105, 203, 301), "mop")
denetle("ana firca kaldirilmis", mod(109, 202, 300), "mop")
denetle("su kapali, fan turbo", mod(103, 200, 300), "vacuum")
denetle("rota ozel, gerisi sade", mod(102, 202, 302), "custom")

print("\nEmis kodlari")
for kod, beklenen in ((101, "quiet"), (102, "balanced"), (103, "turbo"),
                      (104, "max"), (108, "maxPlus"), (110, "smartPlan"),
                      (105, "off"), (109, "off"), (106, "custom")):
    denetle("fan_power %d" % kod, emis(kod), beklenen)
denetle("bilinmeyen kod 177", emis(177), "custom")

print("\nYazma tablosu okuma tablosuyla tutarli olmali")
for ad in (b"quiet", b"balanced", b"turbo", b"max", b"maxPlus", b"smartPlan"):
    kod = modes.SUCTION_TO_CODE[ad]
    denetle("%s -> %d -> geri" % (ad.decode(), kod), emis(kod), ad.decode())

print("\n%d gecti, %d kaldi" % (gecti, basarisiz))
sys.exit(1 if basarisiz else 0)
