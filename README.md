# FlightTimer (WoW Forever)

A lightweight, zero-dependency World of Warcraft: Forever addon (`Interface: 16001`) that:

1. **Shows flight duration at Flight Masters** — Hover over any reachable destination on the flight map to see how long the flight will take (including hop count for multi-hop routes).
2. **Shows remaining time while flying** — Displays a clean, draggable countdown bar showing your destination and time remaining until landing.
3. **Learns exact routes automatically** — Pre-seeded with Classic Azeroth flight times (Alliance & Horde). Any route you fly (including new WoW Forever flight points) is automatically timed and saved to `FlightTimerDB`, and unseen routes are estimated from map distance until you fly them once.

## Installation

Copy the `FlightTimer` folder into your WoW Forever `AddOns` directory:

```text
World of Warcraft\_forever_\Interface\AddOns\FlightTimer\
├── FlightTimer.toc
├── Data.lua
└── FlightTimer.lua
```

Restart the game (or run `/reload`) and enable **FlightTimer** in the AddOns menu.

## Slash Commands

- `/ft test` — Preview a 15-second demo flight bar so you can drag it into position right away.
- `/ft reset` — Reset the timer bar back to its default top-center position.
- `/ft clear` — Clear your recorded flight times (keeps built-in defaults).
