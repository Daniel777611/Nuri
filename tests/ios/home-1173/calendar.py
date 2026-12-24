"""Run the shipping civil-day type from a checkout, independent of wall clock."""
from pathlib import Path
import subprocess
import sys
import tempfile

source = (Path(sys.argv[1]) / "Alpha" / "AlphaForYou.swift").read_text()
start = source.index("struct AlphaHomeDays:")
end = source.index("\n}", start) + 2
suite = r'''
let cases = [
    ("2026-03-09T05:05:00Z", "America/Chicago", "2026-03-09", "2026-03-08"),
    ("2026-11-02T05:30:00Z", "America/Chicago", "2026-11-01", "2026-10-31"),
    ("2026-11-02T06:05:00Z", "America/Chicago", "2026-11-02", "2026-11-01"),
    ("2027-01-01T00:00:00Z", "America/Los_Angeles", "2026-12-31", "2026-12-30"),
    ("2027-01-01T00:00:00Z", "Asia/Tokyo", "2027-01-01", "2026-12-31"),
    ("2028-02-29T16:00:00Z", "Asia/Taipei", "2028-03-01", "2028-02-29")
]
for (at, tz, today, previous) in cases {
    let clock = ISO8601DateFormatter().date(from: at)!
    let pair = AlphaHomeDays(now: clock, zone: TimeZone(identifier: tz)!)
    precondition(pair.today == today && pair.yesterday == previous, "\(tz) \(pair)")
}
print("PASS calendar", cases.count)
'''
with tempfile.TemporaryDirectory() as folder:
    path = Path(folder) / "CalendarTest.swift"
    path.write_text("import Foundation\n" + source[start:end] + "\n" + suite)
    subprocess.run(["xcrun", "swift", str(path)], check=True)
