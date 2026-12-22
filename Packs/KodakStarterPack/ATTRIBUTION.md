# Kodak Starter Pack — Attribution & License

This add-on pack is distributed under the **MIT License**.

## Data Attribution

Digitized datasheet measurements for **Kodak Vision3 500T (5219)**, **Kodak Portra 400**, **Kodak Tri-X 400**, **Kodak Vision 2383**, and **Kodak Endura Premier** are adapted from [`JanLohse/spectral_film_lut`](https://github.com/JanLohse/spectral_film_lut) (MIT License, Copyright (c) 2026 Jan Lohse; full text in [`LICENSE-spectral_film_lut.txt`](LICENSE-spectral_film_lut.txt)), resampled onto Latent's uniform 81-band (380–780 nm, 5 nm) grid and paired with Latent's optical/grain simulation parameters.

**Kodak Portra 400** has dye curves estimated from the datasheet's neutral and D-min curves with the method of `spectral_film_lut`, because Kodak publishes no separate ones for Portra. Its H&D curves end about 6.6 stops above middle gray while still rising, so the data has no highlight shoulder.

**Kodak Ektachrome E100** was written for Latent (MIT License) with smooth curves. It is not digitized from Kodak's datasheet, and its data matches no film in the upstream dataset above. Only its grain is fitted to a Kodak figure (diffuse RMS granularity 8).

## Trademark Disclaimer

Film, paper, and manufacturer names are trademarks of their respective owners and are used solely for nominative identification of simulated photographic materials. Latent is not affiliated with or endorsed by Eastman Kodak Company or any film manufacturer.
