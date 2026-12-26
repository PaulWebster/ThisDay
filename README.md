# This Day — Lyrion Music Server Plugin

**This Day** brings daily music history directly into Lyrion Music Server (LMS), highlighting notable album releases and musician births/deaths for today's date—or any day of the year.

## Highlights

* **Material Skin Home Extras:** Adds **Albums Released On This Day**, **People on This Day** and **Recent Deaths** rows directly to the Material Skin Home screen, with automatic midnight rollover updates.
* **Full Menu Browsing:** Browse today's albums and people or jump to any month and day under **My Apps > This Day** across Material Skin, Default Skin, and Squeezebox hardware players (such as Squeezebox Radio and Touch).
* **Rich Details & Artwork:** View cover art, artist biographies, release details, Rock & Roll Hall of Fame inductions, and curated list appearances.
* **Local Library & Streaming Integration:**
  * One-click search in your local LMS library for matching artists, bands and albums.
  * Optional **Only Show Artists in Local Library** filter in plugin settings.
  * Optional **Hide cause of death** if it feels too morbid via plugin settings.
    * note it might appear as text in the biography
  * Direct playback links via installed Spotify and YouTube plugins when available.
* **Smart Caching & Pacing:** Uses LMS's built-in disk cache with automatic daily refresh and request pacing to keep browsing fast and lightweight.
* **Code written with substantial help from Google Gemini AI but with no automatic commits

## Requirements

* **Lyrion Music Server (LMS)** 9.x
* **Material Skin** (optional, required for Home Screen Extra rows)

## Installation

1. Add the repository URL to **LMS Settings > Manage Plugins > Additional Repositories** (or extract the `ThisDay` folder into your LMS `Plugins` directory).
2. Enable **This Day** and restart Lyrion Music Server.
3. *(Optional)* In **Material Skin**, open the Home screen menu (**Configure Home Screen**) to enable the **Albums Released On This Day**, **People on This Day** and **Recent Deaths** Home Extra rows.

## Credits

* Music history data sourced from [musicthisday.com](https://musicthisday.com)
* Deaths and biographies sourced from [wikipedia.com](https://en.wikipedia.org/wiki/Lists_of_deaths_in_popular_music)
