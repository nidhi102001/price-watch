# Urban Yog price tracker.
# Reads the product Google Sheet, fetches current prices from the website and
# every marketplace link in the sheet, saves them to docs/data.json (used by
# the dashboard) and emails one alert per price change.
#
# Env vars (set as GitHub Actions secrets):
#   SHEET_ID        Google Sheet id (sheet must be "anyone with link can view")
#   SMTP_USER       Gmail address that sends alerts
#   SMTP_PASSWORD   Gmail app password
#   ALERT_TO        address(es) that receive alerts, comma-separated (defaults to SMTP_USER)
#   SPAPI_CLIENT_ID / SPAPI_CLIENT_SECRET / SPAPI_REFRESH_TOKEN
#                   Amazon Seller Central app keys (optional, makes Amazon reliable)
#   MAC_PLATFORMS   platforms checked by your Mac instead of GitHub (e.g. "myntra");
#                   the main run takes their prices from docs/mac_prices.json
#   ONLY_PLATFORMS  set by the Mac workflow: check just these platforms and write
#                   docs/mac_prices.json instead of the dashboard data

require "net/http"
require "uri"
require "json"
require "csv"
require "time"

SHEET_ID = ENV["SHEET_ID"].to_s.strip.empty? ? "1YeBHfPhI035LQnUNbi8CJZpmsdHVoQdvP-6u7Pu2X7Q" : ENV["SHEET_ID"].strip
DATA_FILE = File.join(__dir__, "docs", "data.json")
MAC_FILE = File.join(__dir__, "docs", "mac_prices.json")
MAC_STALE_HOURS = 3 # older Mac readings are shown as out of date
# Amazon on the Mac: stop after this many refusals in a row, wait, then try the
# remaining links again (pauses in seconds), all within the time limit.
AMAZON_REFUSALS = 3
AMAZON_ROUNDS = [60, 120, 180].freeze
AMAZON_TIME_LIMIT = 15 * 60
REFUSED = /HTTP (429|5\d\d)|captcha|network error/i
def env_list(name); ENV[name].to_s.downcase.split(/[,\s]+/).reject(&:empty?); end
ONLY_PLATFORMS = env_list("ONLY_PLATFORMS")
MAC_PLATFORMS = env_list("MAC_PLATFORMS")
# Sites that refuse automated checks even from your Mac (bot walls), so their
# links in the sheet are kept for reference but not checked or shown.
UNTRACKED = %w[nykaa zepto].freeze
HISTORY_LIMIT = 24 * 30 # keep ~30 days of hourly points
UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 " \
     "(KHTML, like Gecko) Chrome/131.0 Safari/537.36"

# Sheet column header -> platform key. Add a column with one of these headers
# (e.g. "Meesho URL") and the tracker picks it up automatically.
# A column counts when its header is the platform name, optionally followed by
# "URL" or "link" ("Myntra", "Myntra URL"). "Last Myntra Price" is ignored.
def col(name)
  /\A\s*#{name}(\s*(url|link))?\s*\z/i
end

PLATFORMS = {
  "website"  => { label: "Urban Yog", header: col("website") },
  "amazon"   => { label: "Amazon",    header: col("amazon") },
  "flipkart" => { label: "Flipkart",  header: col("flipkart") },
  "myntra"   => { label: "Myntra",    header: col("myntra") },
  "nykaa"    => { label: "Nykaa",     header: col("nykaa") },
  "meesho"   => { label: "Meesho",    header: col("meesho") },
  "jiomart"  => { label: "JioMart",   header: col("jio\\s*mart") },
  "ajio"     => { label: "Ajio",      header: col("ajio") },
  "blinkit"  => { label: "Blinkit",   header: col("blinkit") },
  "zepto"    => { label: "Zepto",     header: col("zepto") },
  "instamart"=> { label: "Instamart", header: col("(swiggy\\s*)?instamart") },
}.freeze

# Fetch with curl: some stores block Ruby's built-in HTTP client but accept curl.
def http_get(url, ua = UA)
  require "open3"
  out, err, st = Open3.capture3(
    "curl", "-sS", "-L", "--compressed", "--max-time", "40",
    "-A", ua, "-H", "Accept-Language: en-IN,en;q=0.9",
    "-H", "Accept: text/html,application/json;q=0.9,*/*;q=0.8",
    "-w", "\n%{http_code}", url,
    binmode: true
  )
  raise "network error: #{err.strip}" unless st.success?
  body, _, code = out.rpartition("\n")
  raise "HTTP #{code}" unless code.start_with?("2")
  body.force_encoding("UTF-8")
end

# Sites sometimes answer "busy" (429/503) to cloud servers; wait and try again.
def fetch_with_retry(attempts = 4)
  tries = 0
  begin
    tries += 1
    yield
  rescue StandardError => e
    raise unless tries < attempts && e.message =~ /HTTP (429|503|500|502)|captcha|timed? ?out|reset/i
    sleep(3 * tries + rand(3))
    retry
  end
end

def money(str)
  return nil if str.nil?
  v = str.to_s.gsub(/[^\d.]/, "")
  v.empty? ? nil : v.to_f.round
end

# Strip tracking junk so links stay short and stable.
def clean_url(url, platform)
  url = url.to_s.strip
  return nil unless url =~ %r{\Ahttps?://}i # "-", "NA", blank = not sold there
  case platform
  when "amazon"
    asin = url[%r{/(?:dp|gp/product)/([A-Z0-9]{10})}, 1]
    asin ? "https://www.amazon.in/dp/#{asin}" : url
  when "flipkart"
    u = URI(url)
    pid = URI.decode_www_form(u.query.to_s).to_h["pid"]
    "https://www.flipkart.com#{u.path}" + (pid ? "?pid=#{pid}" : "")
  when "website"
    url.split("?").first
  else
    url
  end
rescue URI::InvalidURIError
  url
end

# --- price extractors: each returns { price:, mrp:, in_stock: } -------------

# One request for the whole Shopify catalog (per-product requests get rate-limited).
def shopify_catalog(base)
  @catalog ||= {}
  @catalog[base] ||= begin
    all = {}
    (1..10).each do |page|
      batch = JSON.parse(http_get("#{base}/products.json?limit=250&page=#{page}"))["products"]
      batch.each { |p| all[p["handle"]] = p }
      break if batch.size < 250
    end
    all
  end
end

def fetch_website(url)
  u = URI(url)
  handle = u.path[%r{/products/([^/?#]+)}, 1] or raise "not a product link"
  # Read the catalog once per run; if the store throttles it, read the product page instead.
  unless @catalog_failed
    begin
      p = shopify_catalog("#{u.scheme}://#{u.host}")[handle]
    rescue StandardError
      @catalog_failed = true
    end
  end
  unless p
    html = http_get(url)
    price = money(html[/property="og:price:amount"\s+content="([\d.,]+)"/, 1])
    raise "price not found" unless price
    return { price: price, mrp: nil, in_stock: true } # MRP is kept from the last catalog read
  end
  v = p["variants"].find { |x| x["available"] } || p["variants"].first
  { price: money(v["price"]), mrp: money(v["compare_at_price"]),
    in_stock: p["variants"].any? { |x| x["available"] } }
end

# --- Amazon Selling Partner API (official seller API) --------------------------
# Used when these secrets exist; otherwise the tracker reads the public page.
#   SPAPI_CLIENT_ID, SPAPI_CLIENT_SECRET, SPAPI_REFRESH_TOKEN
SPAPI_HOST = "https://sellingpartnerapi-eu.amazon.com" # India is served by the EU region
AMAZON_IN_MARKETPLACE = "A21TJRUUN4KGV"

def spapi_enabled?
  %w[SPAPI_CLIENT_ID SPAPI_CLIENT_SECRET SPAPI_REFRESH_TOKEN].all? { |k| !ENV[k].to_s.strip.empty? }
end

def spapi_token
  return @spapi_token if @spapi_token && Time.now < @spapi_token_expiry
  res = Net::HTTP.post_form(URI("https://api.amazon.com/auth/o2/token"),
    "grant_type" => "refresh_token",
    "refresh_token" => ENV["SPAPI_REFRESH_TOKEN"].strip,
    "client_id" => ENV["SPAPI_CLIENT_ID"].strip,
    "client_secret" => ENV["SPAPI_CLIENT_SECRET"].strip)
  body = JSON.parse(res.body) rescue {}
  raise "Amazon API login failed: #{body['error_description'] || res.code}" unless res.is_a?(Net::HTTPSuccess)
  @spapi_token_expiry = Time.now + body["expires_in"].to_i - 120
  @spapi_token = body["access_token"]
end

def spapi_get(path, params)
  uri = URI(SPAPI_HOST + path)
  uri.query = URI.encode_www_form(params)
  req = Net::HTTP::Get.new(uri)
  req["x-amz-access-token"] = spapi_token
  req["user-agent"] = "UrbanYogPriceWatch/1.0 (Language=Ruby)"
  res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 15, read_timeout: 30) { |h| h.request(req) }
  raise "HTTP #{res.code}" if res.code == "429" || res.code.start_with?("5")
  body = JSON.parse(res.body) rescue {}
  unless res.is_a?(Net::HTTPSuccess)
    msg = Array(body["errors"]).map { |e| e["message"] }.join("; ")
    raise "Amazon API: #{msg.empty? ? res.code : msg}"
  end
  body
end

# Price a shopper sees: the Buy Box price, else the lowest new offer.
def fetch_amazon_api(asin)
  sleep 2.2 # the pricing API allows about one call every 2 seconds
  p = spapi_get("/products/pricing/v0/items/#{asin}/offers",
                "MarketplaceId" => AMAZON_IN_MARKETPLACE, "ItemCondition" => "New")["payload"] || {}
  s = p["Summary"] || {}
  pick = ->(list) { Array(list).find { |x| x["condition"].to_s.casecmp?("new") } || Array(list).first }
  bb = pick.(s["BuyBoxPrices"])
  low = pick.(s["LowestPrices"])
  src = bb || low
  price = src && money((src["ListingPrice"] || src["LandedPrice"] || {})["Amount"])
  offers = s["TotalOfferCount"].to_i
  raise "no offer data from Amazon API" if price.nil? && offers.positive?
  mrp = money((s["ListPrice"] || {})["Amount"])
  { price: price, mrp: mrp, in_stock: offers.positive? }
end

def fetch_amazon(url)
  if spapi_enabled? && (asin = url[%r{/dp/([A-Z0-9]{10})}, 1])
    begin
      return fetch_with_retry(3) { fetch_amazon_api(asin) }
    rescue StandardError => e
      warn "  Amazon API failed (#{e.message}), trying the product page"
    end
  end
  html = http_get(url)
  raise "blocked (captcha)" if html.include?("validateCaptcha") || html.include?("Robot Check")
  # The main buy-box price lives in the core price block.
  block = html[/id="corePriceDisplay_desktop_feature_div".{0,6000}/m] ||
          html[/id="corePrice_feature_div".{0,4000}/m] || html
  price = money(block[/a-price-whole">([\d,]+)/, 1])
  mrp = money(block[/M\.R\.P\.:.{0,300}?a-offscreen">₹([\d,.]+)/m, 1]) ||
        money(block[/a-text-price"[^>]*>\s*<span class="a-offscreen">₹([\d,.]+)/m, 1])
  # Read stock only from the visible availability line: the words "Currently unavailable"
  # also sit in a hidden list of page labels on every product, in stock or not.
  avail = html[/id="availability".{0,1500}/m].to_s.split("<script").first.to_s
  in_stock = !(avail =~ /Currently unavailable|out of stock/i || html.include?('id="outOfStock"'))
  raise "price not found" unless price || !in_stock
  { price: price, mrp: mrp, in_stock: in_stock }
end

def fetch_flipkart(url)
  html = http_get(url)
  ld = html.scan(%r{<script[^>]*type="application/ld\+json"[^>]*>(.*?)</script>}m).flatten
  ld.each do |blob|
    items = Array(JSON.parse(blob)) rescue next
    items.each do |it|
      offers = it.is_a?(Hash) && it["offers"]
      next unless offers
      offers = offers.first if offers.is_a?(Array)
      return { price: money(offers["price"]), mrp: nil,
               in_stock: offers["availability"].to_s !~ /OutOfStock/i }
    end
  end
  price = money(html[/"finalPrice":\{[^}]*"value":(\d+)/, 1]) || money(html[/"price":(\d+)/, 1])
  raise "price not found" unless price
  { price: price, mrp: money(html[/"mrp":\{[^}]*"value":(\d+)/, 1]),
    in_stock: !html.match?(/Sold Out|Currently unavailable/i) }
end

# Generic fallback for Meesho, Myntra, JioMart, Nykaa, Ajio: schema.org
# product data or Open Graph price tags, which these sites all publish.
def fetch_generic(url)
  parse_generic(http_get(url))
end

def parse_generic(html)
  html.scan(%r{<script[^>]*type="application/ld\+json"[^>]*>(.*?)</script>}m).flatten.each do |blob|
    data = JSON.parse(blob) rescue next
    Array(data["@graph"] || data).each do |it|
      next unless it.is_a?(Hash) && it["offers"]
      o = it["offers"].is_a?(Array) ? it["offers"].first : it["offers"]
      p = money(o["price"] || o["lowPrice"])
      return { price: p, mrp: nil, in_stock: o["availability"].to_s !~ /OutOfStock/i } if p
    end
  end
  p = money(html[/property="product:price:amount"\s+content="([\d.,]+)"/, 1]) ||
      money(html[/"sellingPrice":\s*"?([\d.]+)/, 1]) ||
      money(html[/"offerPrice":\s*"?([\d.]+)/, 1])
  raise "price not found" unless p
  { price: p, mrp: nil, in_stock: true }
end

# Prices your Mac checked (sites that block GitHub's servers), keyed by link.
def mac_price(url)
  @mac ||= File.exist?(MAC_FILE) ? JSON.parse(File.read(MAC_FILE)) : { "listings" => {} }
  m = @mac["listings"][url]
  raise "waiting for your Mac to check this link" unless m
  raise m["error"] if m["error"]
  checked = Time.parse(m["checked"])
  if (Time.now - checked) / 3600 > MAC_STALE_HOURS
    raise "your Mac has not checked since #{checked.getlocal('+05:30').strftime('%d %b, %I:%M %p')} (asleep or off?)"
  end
  { price: m["price"], mrp: m["mrp"], in_stock: m["in_stock"], checked: m["checked"] }
end

def fetch_price(platform, url)
  if MAC_PLATFORMS.include?(platform) && ONLY_PLATFORMS.empty?
    # Use your Mac's reading when it is recent; otherwise try from GitHub as usual.
    begin
      return mac_price(url)
    rescue StandardError => mac_err
      begin
        return fetch_with_retry(platform == "amazon" ? 2 : 1) { fetch_price_once(platform, url) }
      rescue StandardError
        raise mac_err
      end
    end
  end
  # Amazon page reads get one retry only, so a run stays well under an hour.
  fetch_with_retry(platform == "amazon" ? 2 : 3) { fetch_price_once(platform, url) }
end

MOBILE_UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1".freeze

# Myntra sometimes sends cloud servers a cut-down page, so try the desktop
# page first and the mobile page second, and record what came back if both fail.
def fetch_myntra(url)
  notes = []
  [UA, MOBILE_UA].each do |ua|
    html = http_get(url, ua)
    r = parse_myntra(html, url)
    return r if r
    title = html[%r{<title>([^<]{0,80})}i, 1].to_s.strip
    notes << "#{ua == UA ? "desktop" : "mobile"}: #{html.bytesize / 1024} KB, title #{title.empty? ? "none" : title}"
  end
  raise "price not found (#{notes.join("; ")})"
end

def parse_myntra(html, url)
  style = url[%r{/(\d{6,})(?:/|\?|$)}, 1]
  # The page data holds "price":{"mrp":1499,"discounted":999} for the product shown.
  if html =~ /"price":\{"mrp":(\d+),"discounted":(\d+)\}/
    raise "page is for a different product" if style && !html.include?(style)
    return { price: $2.to_i, mrp: $1.to_i, in_stock: !html.include?(%q("outOfStock":true)) }
  end
  # The mobile page keeps the same numbers as separate "discounted" and "mrp" fields.
  disc = html[/"discounted":(\d+)/, 1]
  if disc && (style.nil? || html.include?(style))
    mrp = html[/"mrp":(\d+)/, 1]
    return { price: disc.to_i, mrp: mrp && mrp.to_i, in_stock: !html.include?(%q("outOfStock":true)) }
  end
  # Fall back to the standard product data (schema.org / Open Graph) on the page.
  parse_generic(html).merge(mrp: nil)
rescue RuntimeError => e
  raise if e.message.start_with?("page is for")
  nil
end

# Blinkit: the page lists products as records; ours has "product_id":<prid from the link>.
# Without a delivery location Blinkit marks items out of stock, so a price above 0
# counts as available; price 0 means Blinkit isn't selling it right now.
def fetch_blinkit(url)
  html = http_get(url)
  id = url[%r{/prid/(\d+)}, 1] or raise "link has no product id (prid)"
  rec = html[/\{[^{}]*"product_id":#{id}[,}][^{}]*\}/] or raise "price not found"
  price = rec[/"price":(\d+)/, 1].to_i
  mrp = rec[/"mrp":(\d+)/, 1].to_i
  raise "not available on Blinkit right now" if price.zero?
  { price: price, mrp: mrp.positive? ? mrp : nil, in_stock: true }
end

# Instamart: the standard product data has the selling price; the MRP sits next to
# the same selling price in the page data.
def fetch_instamart(url)
  html = http_get(url)
  price = html[/"offers":\s*\{[^}]*?"price":\s*"?([\d.]+)/m, 1] or raise "price not found"
  price = price.to_f.round
  in_stock = html[/"offers":\s*\{[^}]*?"availability":\s*"([^"]+)/m, 1].to_s !~ /OutOfStock/i
  mrp = html[/"mrp":\{"currencyCode":"INR","units":"(\d+)"[^}]*\},"offerPrice":\{"currencyCode":"INR","units":"#{price}"/, 1]
  { price: price, mrp: mrp && mrp.to_i, in_stock: in_stock }
end

def fetch_price_once(platform, url)
  case platform
  when "myntra"   then fetch_myntra(url)
  when "website"  then fetch_website(url)
  when "amazon"   then fetch_amazon(url)
  when "flipkart" then fetch_flipkart(url)
  when "blinkit"  then fetch_blinkit(url)
  when "instamart" then fetch_instamart(url)
  else fetch_generic(url)
  end
end

# --- email -------------------------------------------------------------------

def send_alert(product, label, old_p, new_p, url)
  user = ENV["SMTP_USER"]
  pass = ENV["SMTP_PASSWORD"]
  return puts("  (email not configured, skipping alert)") if user.to_s.empty? || pass.to_s.empty?
  require "net/smtp"
  # ALERT_TO can hold several addresses separated by commas.
  to = ENV["ALERT_TO"].to_s.split(/[,;\s]+/).reject(&:empty?)
  to = [user] if to.empty?
  up = new_p > old_p
  pct = ((new_p - old_p) * 100.0 / old_p).round(1)
  subject = "#{up ? '🔺 Price up' : '🔻 Price down'}: #{product} on #{label} ₹#{old_p} → ₹#{new_p}"
  body = <<~TXT
    #{product}
    Platform: #{label}
    Old price: ₹#{old_p}
    New price: ₹#{new_p}  (#{up ? '+' : ''}#{pct}%)
    Checked: #{Time.now.getlocal('+05:30').strftime('%d %b %Y, %I:%M %p IST')}

    Listing: #{url}
    Dashboard: #{ENV['DASHBOARD_URL']}
  TXT
  msg = "From: Price Tracker <#{user}>\r\nTo: #{to.join(", ")}\r\n" \
        "Subject: =?UTF-8?B?#{[subject].pack('m0')}?=\r\n" \
        "MIME-Version: 1.0\r\nContent-Type: text/plain; charset=UTF-8\r\n\r\n#{body}"
  smtp = Net::SMTP.new("smtp.gmail.com", 587)
  smtp.enable_starttls
  smtp.start("localhost", user, pass, :login) { |s| s.send_message(msg, user, to) }
  puts "  emailed: #{subject}"
rescue StandardError => e
  warn "  email failed: #{e.message}"
end

# --- main ----------------------------------------------------------------------

csv = http_get("https://docs.google.com/spreadsheets/d/#{SHEET_ID}/export?format=csv")
rows = CSV.parse(csv, headers: true)
cols = PLATFORMS.transform_values { |p| rows.headers.compact.find { |h| h =~ p[:header] } }

# Mac mode: check only the listed platforms and save them for the main run.
unless ONLY_PLATFORMS.empty?
  started = Time.now
  last_good = File.exist?(MAC_FILE) ? (JSON.parse(File.read(MAC_FILE))["listings"] || {}) : {}
  out = {}
  read_link = lambda do |key, url|
    t = Time.now.utc.iso8601
    begin
      # Amazon gets one try here; refused links are tried again, slowly, at the end.
      r = key == "amazon" ? fetch_price_once(key, url) : fetch_price(key, url)
      out[url] = { "price" => r[:price], "mrp" => r[:mrp], "in_stock" => r[:in_stock], "checked" => t, "error" => nil }
      puts "#{key}: Rs #{r[:price]}  #{url}"
    rescue StandardError => e
      out[url] = { "checked" => t, "error" => e.message }
      puts "#{key}: ERROR #{e.message}  #{url}"
    end
    out[url]["error"].to_s =~ REFUSED ? :refused : :done
  end

  waiting = []        # Amazon links still to be read
  refused_in_row = 0
  rows.each do |row|
    PLATFORMS.each_key do |key|
      next unless ONLY_PLATFORMS.include?(key) && cols[key]
      url = clean_url(row[cols[key]], key)
      next if url.nil? || out[url] || waiting.include?(url) || UNTRACKED.include?(key)
      if key == "amazon"
        # Once Amazon starts refusing, leave the rest for later instead of pushing on.
        if refused_in_row >= AMAZON_REFUSALS
          waiting << url
          next
        end
        if read_link.call(key, url) == :refused
          waiting << url
          refused_in_row += 1
        else
          refused_in_row = 0
        end
        sleep(3 + rand(3))
      else
        read_link.call(key, url)
        sleep 1
      end
    end
  end

  AMAZON_ROUNDS.each do |pause|
    break if waiting.empty? || Time.now - started + pause > AMAZON_TIME_LIMIT
    puts "Amazon: #{waiting.size} links left, trying again in #{pause} seconds"
    sleep pause
    refused_in_row = 0
    waiting.dup.each do |url|
      break if refused_in_row >= AMAZON_REFUSALS || Time.now - started > AMAZON_TIME_LIMIT
      waiting.delete(url)
      if read_link.call("amazon", url) == :refused
        waiting << url # to the back, so the next round starts with other links
        refused_in_row += 1
      else
        refused_in_row = 0
      end
      sleep(8 + rand(5))
    end
  end

  # Still refused: keep this Mac's last good price while it is recent enough to use.
  kept = 0
  waiting.each do |url|
    g = last_good[url]
    if g && g["price"] && g["error"].nil? && Time.now - Time.parse(g["checked"]) < MAC_STALE_HOURS * 3600
      out[url] = g
      kept += 1
    else
      out[url] ||= { "checked" => Time.now.utc.iso8601, "error" => "Amazon refused this check" }
    end
  end

  File.write(MAC_FILE, JSON.pretty_generate("updated" => Time.now.utc.iso8601, "listings" => out))
  puts "Done: #{out.values.count { |v| v['error'].nil? } - kept} of #{out.size} links read, #{kept} Amazon prices kept from an earlier check."
  exit
end

old = File.exist?(DATA_FILE) ? JSON.parse(File.read(DATA_FILE)) : { "products" => [] }
old_by_name = old["products"].to_h { |p| [p["name"], p] }
now = Time.now.utc.iso8601
alerts = 0

products = rows.map do |row|
  name = row[rows.headers.first].to_s.strip
  next if name.empty?
  # The same product listed twice in the sheet is checked once.
  (@seen ||= {})[name.downcase] ? (puts("#{name} (repeated row, skipped)"); next) : (@seen[name.downcase] = true)
  puts name
  prev = old_by_name[name] || {}
  listings = {}
  PLATFORMS.each_key do |key|
    url = clean_url(row[cols[key]], key) if cols[key]
    next if url.nil? || UNTRACKED.include?(key)
    before = (prev["listings"] || {})[key] || {}
    entry = { "url" => url, "history" => before["history"] || [] }
    begin
      r = fetch_price(key, url)
      entry.merge!("price" => r[:price], "mrp" => r[:mrp] || before["mrp"], "in_stock" => r[:in_stock],
                   "checked" => r[:checked] || now, "error" => nil)
      old_p = before["price"]
      if r[:price] && old_p && r[:price] != old_p
        entry["changed"] = now
        entry["previous_price"] = old_p
        send_alert(name, PLATFORMS[key][:label], old_p, r[:price], url)
        alerts += 1
      else
        entry["changed"] = before["changed"]
        entry["previous_price"] = before["previous_price"]
      end
      if r[:price] && entry["history"].last&.dig("p") != r[:price]
        entry["history"] << { "t" => now, "p" => r[:price] }
      end
      entry["history"] = entry["history"].last(HISTORY_LIMIT)
      puts "  #{key}: ₹#{r[:price]}"
    rescue StandardError => e
      # Keep the last known price; mark it as stale.
      entry.merge!(before.slice("price", "mrp", "in_stock", "checked", "changed", "previous_price"))
      entry["error"] = e.message
      puts "  #{key}: ERROR #{e.message}"
    end
    listings[key] = entry
    next if entry["error"].nil? && entry["checked"] != now # came from the Mac file, no pause needed
    sleep(key == "amazon" ? 3 + rand(3) : (key == "website" ? 0.3 : 1))
  end
  { "name" => name, "listings" => listings }
end.compact

File.write(DATA_FILE, JSON.pretty_generate(
  "updated" => now,
  "platforms" => PLATFORMS.transform_values { |p| p[:label] },
  "products" => products,
))
# A plain price table for the Google Sheet (its "Live prices" tab reads it with
# IMPORTDATA): one row per product, one column per platform, blank = no price.
SHEET_COLS = %w[website amazon flipkart myntra blinkit nykaa instamart zepto].freeze
checked_ist = Time.parse(now).getlocal("+05:30").strftime("%-d %b %Y, %-I:%M %p")
File.write(File.join(__dir__, "docs", "prices.csv"), CSV.generate do |out|
  out << ["Product name"] + SHEET_COLS + ["Last Checked"]
  products.each do |p|
    out << [p["name"]] + SHEET_COLS.map { |k| p["listings"].dig(k, "price") } + [checked_ist]
  end
end)
puts "Done: #{products.size} products, #{alerts} price changes."
