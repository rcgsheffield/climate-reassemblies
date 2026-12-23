# Climate ReAssemblies

An interactive website for Climate ReAssemblies, a project exploring the intersection of climate change, art and technology. Visitors browse stories, tools and resources from climate assemblies, collect the items that interest them, and reassemble them in their own "Rehearsal Room".

## Stack

- [Kirby 5](https://getkirby.com) (flat-file CMS, no database)
- PHP 8.2 to 8.5
- Plain CSS and JavaScript, with no build step
- [GSAP](https://gsap.com) (with ScrollTrigger and SplitText), loaded from jsDelivr
- Adobe Fonts (Typekit), plus local fonts in `assets/fonts/`

Kirby is committed to the repository, so there are no dependencies to install.

## Running locally

```sh
git clone https://github.com/Polentz/climate-reassemblies.git
cd climate-reassemblies
php -S localhost:8000 kirby/router.php
```

Then open <http://localhost:8000>. Use `localhost` as the host name: this loads `site/config/config.localhost.php`, which turns on debug mode.

## Editing content

The Kirby Panel is at <http://localhost:8000/panel>. On a fresh clone it asks you to create the first account. Accounts are stored in `site/accounts/`, which is not committed.

Content is stored as text and media files in `content/` and is tracked in Git, so changes made in the Panel appear as file changes to commit.

- **Pages:** published (listed) pages appear in the main navigation.
- **Site settings:** the Panel's site view holds the Film and Podcast content, external navigation links, the Collect & ReAssemble texts and the footer.
- **Blocks:** pages are built from content blocks. Mark an item as *collectable* to give it a "Collect" button.

## Project structure

```
assets/           CSS, JavaScript, fonts and icons
content/          Pages, media and site settings
kirby/            Kirby core (don't edit)
site/
  blueprints/     Panel fields and blocks
  config/         Site configuration
  plugins/        Helper functions used by the templates
  snippets/       Reusable template parts, including one per block
  templates/      Page templates
index.php         Entry point
.htaccess         Apache rewrite rules and headers
```

The front-end behaviour is mostly in `assets/js/script.js` (sections, collection, media players), and the animated header title is in `assets/js/app.js`.

## The collection

A visitor's collection is saved in their browser's `localStorage`. No account or server storage is involved, and clearing site data or switching browser empties it. Only item and page identifiers are saved, so edits to content also show up in existing collections.

## Deployment

The live site runs on Ubuntu 24.04 with nginx and PHP-FPM. Commits to `main` that pass CI are deployed automatically, and the server installs security updates by itself. Content is edited in the live site's Panel and isn't overwritten by deploys. See [deploy/README.md](deploy/README.md) for how this works and how to set up a server.

Kirby requires a [paid license](https://getkirby.com/buy) for public sites. The license file is not committed.
