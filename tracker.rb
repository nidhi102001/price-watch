# Urban Yog price tracker.
# Reads the product Google Sheet, fetches current prices from the website and
# every marketplace link in the sheet, saves them to docs/data.json (used by
# the dashboard) and emails one alert per price change.
#
# Env vars (set as GitHub Actions secrets):
#   SHEET_ID        Google Sheet id (sheet must be "anyone with link can view")
#   SMTP_USER       Gmail address that sends alerts
#   SMTP_PASSWORD   Gmail app password
#   ALERT_TO        address that receives alerts (defaults to SMTP_USER)

require "net/http"
require "uri"
require "json"
require "csv"
require "time"

SHEET_ID = ENV["SHEET_ID"].to_s.strip.empty? ? "1YeBHfPhI035LQnUNbi8CJZpmsdHVoQdvP-6u7Pu2X7Q" : ENV["SHEET_ID"].strip
DATA_FILE = File.join(__dir__, "docs", "data.json")
HISTORY_LIMIT = 24 * 30 # keep ~30 days of hourly points
UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 " \
     "(KHTML, like Gecko) Chrome/131.0 Safari/537.36"

# Sheet column header -> platform key. Add a column with one of these headers
# (e.g. "Meesho URL") and the tracker picks it up automatically.
PLATFORMS = {
  "website"  => { label: "Urban Yog", header: /website\s*url/i },
  "amazon"   => { label: "Amazon",    header: /amazon\s*url/i },
  "flipkart" => { label: "Flipkart",  header: /flipkart\s*url/i },
  "meesho"   => { label: "Meesho",    header: /meesho\s*url/i },
  "myntra"   => { label: "Myntra",    header: /myntra\s*url/i },
  "jiomart"  => { label: "JioMart",   header: /jio\s*mart\s*url/i },
  "nykaa"    => { label: "Nykaa",     header: /nykaa\s*url/i },
  "ajio"     => { label: "Ajio",      header: /ajio\s*url/i },
}.freeze

# Fetch with curl: some stores block Ruby's built-in HTTP client but accept curl.
def http_get(url)
  require "open3"
  out, err, st = Open3.capture3(
    "curl", "-sS", "-L", "--compressed", "--max-time", "40",
    "-A", UA, "-H", "Accept-Language: en-IN,en;q=0.9",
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
    sleep(5 * tries + rand(5))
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
  return nil if url.empty?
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

def fetch_amazon(url)
  html = http_get(url)
  raise "blocked (captcha)" if html.include?("validateCaptcha") || html.include?("Robot Check")
  # The main buy-box price lives in the core price block.
  block = html[/id="corePriceDisplay_desktop_feature_div".{0,6000}/m] ||
          html[/id="corePrice_feature_div".{0,4000}/m] || html
  price = money(block[/a-price-whole">([\d,]+)/, 1])
  mrp = money(block[/M\.R\.P\.:.{0,300}?a-offscreen">₹([\d,.]+)/m, 1]) ||
        money(block[/a-text-price"[^>]*>\s*<span class="a-offscreen">₹([\d,.]+)/m, 1])
  in_stock = !html.include?("Currently unavailable")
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
  html = http_get(url)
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

def fetch_price(platform, url)
  fetch_with_retry { fetch_price_once(platform, url) }
end

def fetch_price_once(platform, url)
  case platform
  when "website"  then fetch_website(url)
  when "amazon"   then fetch_amazon(url)
  when "flipkart" then fetch_flipkart(url)
  else fetch_generic(url)
  end
end

# --- email -------------------------------------------------------------------

def send_alert(product, label, old_p, new_p, url)
  user = ENV["SMTP_USER"]
  pass = ENV["SMTP_PASSWORD"]
  return puts("  (email not configured, skipping alert)") if user.to_s.empty? || pass.to_s.empty?
  require "net/smtp"
  to = ENV["ALERT_TO"].to_s.empty? ? user : ENV["ALERT_TO"]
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
  msg = "From: Price Tracker <#{user}>\r\nTo: #{to}\r\n" \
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

old = File.exist?(DATA_FILE) ? JSON.parse(File.read(DATA_FILE)) : { "products" => [] }
old_by_name = old["products"].to_h { |p| [p["name"], p] }
now = Time.now.utc.iso8601
alerts = 0

products = rows.map do |row|
  name = row[rows.headers.first].to_s.strip
  next if name.empty?
  puts name
  prev = old_by_name[name] || {}
  listings = {}
  PLATFORMS.each_key do |key|
    url = clean_url(row[cols[key]], key) if cols[key]
    next if url.nil?
    before = (prev["listings"] || {})[key] || {}
    entry = { "url" => url, "history" => before["history"] || [] }
    begin
      r = fetch_price(key, url)
      entry.merge!("price" => r[:price], "mrp" => r[:mrp] || before["mrp"], "in_stock" => r[:in_stock],
                   "checked" => now, "error" => nil)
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
    sleep(key == "amazon" ? 4 + rand(4) : 1.5)
  end
  { "name" => name, "listings" => listings }
end.compact

File.write(DATA_FILE, JSON.pretty_generate(
  "updated" => now,
  "platforms" => PLATFORMS.transform_values { |p| p[:label] },
  "products" => products,
))
puts "Done: #{products.size} products, #{alerts} price changes."
