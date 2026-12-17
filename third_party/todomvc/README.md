# TodoMVC — credit

The same small app — a todo list with a counter, filters, editing and
"clear completed" — written in eleven ways of driving a DOM, as the
TodoMVC project (https://github.com/tastejs/todomvc) publishes them
prebuilt. moss loads each in its own engine and drives it as a user
would; that corpus is `lib/web/todomvc_test.zig` (`zig build test`
runs it, `zig build todomvc` runs it alone), and DESIGN.md's "## JavaScript"
section tells what it found.

## What was taken, from where

A shallow clone (`git clone --depth 1`) of
https://github.com/tastejs/todomvc at commit
**ff43b02e59dfa604386bb382034b2cd07c2bcd8a** (2026-05-02, "Revise
README for 2.0.0"). From each example only its committed, prebuilt
`dist/` output was copied, unchanged: no build was run, no package
manager, no other download. Left out: source maps (`*.map`), favicons,
and every example's sources. 107 files, 1.37 MB in all.

| directory | example | what drives the DOM (version per the example's package-lock) | size |
|---|---|---|---|
| `javascript-es6/` | `examples/javascript-es6/dist` | plain ES2015 classes, `innerHTML` templates (webpack bundle) | 21 KB |
| `javascript-es5/` | `examples/javascript-es5/dist` | plain ES5 MVC, one file per part | 48 KB |
| `jquery/` | `examples/jquery/dist` | jQuery 3.6.4, Handlebars 4.7.8, Director 1.2.2 | 214 KB |
| `backbone/` | `examples/backbone/dist` | Backbone 1.4.1, Underscore 1.13.6, jQuery 3.6.4 | 170 KB |
| `react/` | `examples/react/dist` | React 19.2.5, React Router 7.14.2, classnames 2.5.1 (webpack) | 250 KB |
| `preact/` | `examples/preact/dist` | Preact 10.29.1, classnames 2.5.1 (rollup) | 33 KB |
| `vue/` | `examples/vue/dist` | Vue 3.5.33, Vue Router 4.6.4 (vite, an ES module) | 108 KB |
| `svelte/` | `examples/svelte/dist` | Svelte 5.55.5 (vite, an ES module) | 57 KB |
| `lit/` | `examples/lit/dist` | Lit 3.3.2 (custom elements, shadow DOM; rollup) | 45 KB |
| `angular/` | `examples/angular/dist/browser` (+ `dist/3rdpartylicenses.txt`) | Angular 21.2.11, RxJS 7.8.2, zone.js 0.16.1 (ES modules) | 338 KB |
| `web-components/` | `examples/web-components/dist` | plain custom elements, shadow DOM, constructed sheets (Speedometer's variant; ES modules) | 52 KB |

Each app also carries TodoMVC's own `base.js` (todomvc-common) and its
stylesheets (todomvc-app-css), as the example ships them.

## Licences

- `LICENSE.md` — TodoMVC's licence, verbatim (MIT): the apps' own code,
  `base.js`, and everything in the repository "unless otherwise
  specified".
- `angular/3rdpartylicenses.txt` — verbatim from the example's build:
  the full texts for @angular/* (MIT), RxJS (Apache-2.0), tslib (0BSD;
  Lit's bundle also carries tslib's `__decorate` helper), zone.js (MIT),
  todomvc-app-css (CC-BY-4.0) and todomvc-common (MIT).
- `react/app.bundle.js.LICENSE.txt` — verbatim, the bundle's own notices
  (React, ReactDOM, the scheduler, the JSX runtime: MIT; classnames: MIT).
- `jquery/handlebars.min.js` and `web-components/utils/nanoid.js` keep
  their MIT texts in their own headers; `jquery.min.js` and
  `underscore-min.js` keep their notices.
- `licenses/` — one file per library:
  - verbatim from the clone (the `node_modules` the repository commits
    for an older example, `examples/typescript-react`):
    `todomvc-app-css.CC-BY-4.0` (the stylesheets: Creative Commons
    Attribution 4.0, © Sindre Sorhus), `todomvc-common.MIT` (© TasteJS),
    `classnames.MIT` (© Jed Watson), `director.MIT` (© Charlie Robbins,
    Paolo Fragomeni and contributors);
  - the standard licence text with the project's copyright notice, for
    the libraries whose own LICENSE file is not in the clone and could
    not be fetched (the download was scoped to the one clone):
    `react.MIT`, `react-router.MIT`, `vue.MIT`, `vue-router.MIT`,
    `svelte.MIT`, `preact.MIT`, `jquery.MIT`, `underscore.MIT`,
    `backbone.MIT` (all MIT) and `lit.BSD-3-Clause` (BSD 3-Clause, ©
    Google LLC). The licences are the ones each project declares (and
    its bundle's header where it kept one); the notices should be
    checked against the upstream LICENSE files when they are next at
    hand.

The stylesheets are CC-BY-4.0: credit to Sindre Sorhus and the TodoMVC
team, as above; moss uses them unmodified, for the corpus's visibility
checks (an item a filter hides is `display: none` by these sheets).

## Where it is used

Only by tests and tools on the host: `lib/web/todomvc_test.zig` reads
these files at run time (nothing here is embedded in moss's images).
