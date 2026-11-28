# Urban Yog Price Watch

Checks your product prices every hour on urbanyog.com, Amazon, Flipkart and any
other marketplace link in the product sheet. It emails you once for each price
change and keeps a public dashboard up to date.

- `tracker.rb` reads the Google Sheet, fetches prices, writes `docs/data.json`
  and sends alert emails.
- `docs/index.html` is the dashboard.
- `.github/workflows/track.yml` runs everything every hour on GitHub for free.

## Adding products or platforms

Edit the Google Sheet. Each row is a product. Columns the tracker reads:
`Product name`, `Website URL`, `Amazon URL`, `Flipkart URL`, and optionally
`Meesho URL`, `Myntra URL`, `JioMart URL`, `Nykaa URL`, `Ajio URL`.
Leave a cell empty if the product isn't sold there. The sheet must stay shared
as "Anyone with the link can view".

## One-time setup (about 10 minutes)

1. **GitHub account**: sign up at https://github.com/signup (free).
2. **New repository**: https://github.com/new, name it `price-watch`, choose
   **Public** (free Pages hosting needs public on a free plan), then upload all
   files from this folder, keeping the `.github` folder.
3. **Gmail app password**: turn on 2-Step Verification for the Gmail account
   that will send alerts, then create an app password at
   https://myaccount.google.com/apppasswords. Copy the 16-character code.
4. **Secrets**: in the repository go to Settings → Secrets and variables →
   Actions → New repository secret, and add:
   - `SMTP_USER`: the Gmail address
   - `SMTP_PASSWORD`: the app password from step 3
   - `ALERT_TO`: the address that should receive alerts (optional; defaults to `SMTP_USER`)
5. **Pages**: Settings → Pages → Source: **GitHub Actions**.
6. **First run**: Actions tab → "Hourly price check" → **Run workflow**.

Your dashboard link is then `https://<your-github-username>.github.io/price-watch/`.
