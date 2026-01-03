# Session context (vin photo finder)

- Main script: find-vin-photos.ps1
- Run: .\find-vin-photos.ps1 -Vin <VIN> [-DeepSearch]
- Output: vin-<VIN>.json (UTF-8 with BOM)
  - generatedAtUtc uses (Get-Date).ToUniversalTime().ToString("s") + "Z"
  - lots from vehiclebid.info -> IAAI resizer photos (prefers IAAI over Copart)
  - directChecks for stat.vin, auction-history, bidfax, bidinfo, plc.ua, autobidmaster, bid.cars, copart, iaai
  - auctionHistory photos only if URLs contain the VIN; og:image only if VIN in URL
  - statVin fields: photos, lotNumber, damage, location, odometer (Cloudflare may block)
  - extraPhotoSources includes automobileauctioneers.com photos if found
- DuckDuckGo search: direct HTML parse; fallback to r.jina.ai/http://duckduckgo.com/html/?q=...
- Network/TLS fallback: Invoke-PythonWebText (py) used when PowerShell web fails; it clears proxy env vars
- Note: PowerShell/curl can fail downloading automobileauctioneers images; use Python urllib (py) if needed
- Last run: VIN 1C4RJFBG8JC368315 downloaded to photos-1C4RJFBG8JC368315
