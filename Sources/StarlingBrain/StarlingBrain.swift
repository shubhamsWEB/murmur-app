// Starling's brain, ported from Python (src/starling/, Starling @ e369e3e, MIT, Copyright (c) 2026 Starling
// contributors; scripts/licenses/screen-agent-LICENSE.txt) into Swift for Murmur on the Mac. One folder per Python package
// and one file per Python module, same names: `starling/safety/gate.py` is `Safety/Gate.swift`. Module-level functions
// and constants of `starling.x.y` live in the caseless enum `FFXY` (`STSafetyGate.leavesFieldAt`); classes and dataclasses
// keep their Python names. The Python brain is the reference; StarlingBrainTests hold the port to it with fixtures
// recorded from the Python. Plan and conventions: docs/starling-port/PLAN.md.
//
// Starling's own Swift client code (StarlingCore: the line grammar, keys, draw geometry, protocol; StarlingClient:
// capture, executor, accessibility, the companion overlay) is used as it is.

import Foundation
