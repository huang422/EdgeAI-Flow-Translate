# Changelog

## [1.4.2](https://github.com/huang422/EdgeAI-Flow-Translate/compare/v1.4.1...v1.4.2) (2027-01-01)


### Bug Fixes

* speed up model loading and live captions ([6f913d6](https://github.com/huang422/EdgeAI-Flow-Translate/commit/6f913d6ffaabefa7bd4e64856f5f8c99c9d4a243))

## [1.4.1](https://github.com/huang422/EdgeAI-Flow-Translate/compare/v1.4.0...v1.4.1) (2026-11-09)


### Bug Fixes

* stabilize live captions and polish the app UI ([13b9f5e](https://github.com/huang422/EdgeAI-Flow-Translate/commit/13b9f5ed5cc04ef9033563db3e6b02635a10ff46))

## [1.4.0](https://github.com/huang422/EdgeAI-Flow-Translate/compare/v1.3.0...v1.4.0) (2026-08-10)


### Features

* Prompt Composer, bottom-anchored caption band and permission rework ([f4c664f](https://github.com/huang422/EdgeAI-Flow-Translate/commit/f4c664f6c2201d0b3c906b2a19c94deb22fef64d))


### Bug Fixes

* split a prompt-optimizer expression the type checker could not solve in time ([6b1e16e](https://github.com/huang422/EdgeAI-Flow-Translate/commit/6b1e16e65a4ec6a3a028abd18bd472000da851b0))

## [1.3.0](https://github.com/huang422/EdgeAI-Flow-Translate/compare/v1.2.0...v1.3.0) (2026-08-02)


### Features

* ASR accuracy P0 — 2240ms quality tier, language lock, semantic endpointing ([26a0dce](https://github.com/huang422/EdgeAI-Flow-Translate/commit/26a0dcefaa2d56fda4c214ce7dde40f75911f461))
* ASR accuracy, dual-track transcript correction and caption UI polish ([572a6bb](https://github.com/huang422/EdgeAI-Flow-Translate/commit/572a6bb794e6a4d157fe6eed295871d7ffe1c422))
* **core:** add caption band engine, prefix-stable translation and interim source arbiter ([c2f2acd](https://github.com/huang422/EdgeAI-Flow-Translate/commit/c2f2acda547734275acf558a2a80d1d9e43c574c))
* **core:** archive crashed session snapshots instead of overwriting ([ba1b7ef](https://github.com/huang422/EdgeAI-Flow-Translate/commit/ba1b7ef64144a4fcc92f0445c4ec642c3e5442dd))
* first try of speaker diarization with pyannote ([8471418](https://github.com/huang422/EdgeAI-Flow-Translate/commit/84714182caa889c6f73697c05fec062102831e66))
* jump-free caption band overlay, honest model-warming state and lifecycle fixes ([74e29c2](https://github.com/huang422/EdgeAI-Flow-Translate/commit/74e29c238736c6b0369951591ae69278fba00f5e))
* merge speaker diarization (pyannote 3.1) and port to the caption band architecture ([8edfb3c](https://github.com/huang422/EdgeAI-Flow-Translate/commit/8edfb3c36a8bb6eebb045e9118f02ed43f9966b1))

## [1.2.0](https://github.com/huang422/EdgeAI-Flow-Translate/compare/v1.1.0...v1.2.0) (2026-07-03)


### Features

* add VAD live meeting/video mode, switchable translation engine ([0283c11](https://github.com/huang422/EdgeAI-Flow-Translate/commit/0283c11d0249bd45fec00b893d7791e381ffa11a))


### Bug Fixes

* issue where view shadow is clipped ([2e223d8](https://github.com/huang422/EdgeAI-Flow-Translate/commit/2e223d8d18d722d94c2eb539727741826990c0e0))
* prevent overlay caption drag release jump ([914720f](https://github.com/huang422/EdgeAI-Flow-Translate/commit/914720f71b65120f9b7d1009136efb90a37fedbd))

## [1.1.0](https://github.com/huang422/EdgeAI-Flow-Translate/compare/v1.0.0...v1.1.0) (2026-06-29)


### Features

* Add Silero VAD and CI/CD github release-please workflow ([4262128](https://github.com/huang422/EdgeAI-Flow-Translate/commit/4262128370ae824d4fee13663b8893bb5bb9f0bb))
