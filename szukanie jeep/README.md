# Jeep Grand Cherokee SRT search

This script fetches listings and filters for:
- year >= 2017
- mileage <= 70000 km
- total price <= 200000 PLN (after import fees)
- keywords: SRT/SRT8 (configurable)

Sources
- Otomoto (Poland)
- AutoScout24 (DE/AT by default)

Install
python -m pip install -r requirements.txt

Run
python jeep_search.py --pages 2 --autoscout-countries DE,AT

Optional flags
- --require-accident-free   Only keep listings that mention accident-free
- --fx EUR=4.35            Manual exchange rate override (PLN per 1 unit)
- --fixed-fees-pln 1500    Extra fixed costs (transport, registration, etc.)
- --pl-add-excise          Add excise to PL listings too
- --format json --out results.json

Import fee model (estimate)
- PL listings: assume price already includes taxes
- EU listings: add excise (akcyza) based on engine size
- non-EU listings: add duty + VAT + excise

Notes
- Accident-free is a keyword hint only. Verify history and VIN.
- Some sites can block scraping. If results are empty, reduce pages or add delay.
- AutoScout24 prices are treated as EUR by default.
