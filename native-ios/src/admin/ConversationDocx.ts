// The three OPC parts are generated locally. ZIP method 0 (store) needs no
// compressor, platform APIs or external assets. All part names are fixed ASCII.
const crcTable = Uint32Array.from({ length: 256 }, (_, byte) => {
  let n = byte;
  for (let bit = 0; bit < 8; bit++) n = (n >>> 1) ^ (n & 1 ? 0xedb88320 : 0);
  return n;
});

function storedZip(files: Record<string, string>) {
  const encoder = new TextEncoder();
  const entries = Object.entries(files).map(([path, content]) => {
    const data = encoder.encode(content);
    let crc = 0xffffffff;
    for (const byte of data) crc = (crc >>> 8) ^ crcTable[(crc ^ byte) & 0xff];
    return { name: encoder.encode(path), data, crc: crc ^ 0xffffffff, offset: 0 };
  });
  const size = entries.reduce((n, { name, data }) => n + 30 + 46 + 2 * name.length + data.length, 22);
  if (size > 0xffffffff) throw new Error("Document exceeds ZIP32 size");
  const bytes = new Uint8Array(size);
  const view = new DataView(bytes.buffer);
  let pos = 0;
  function u16(value: number) { view.setUint16(pos, value, true); pos += 2; }
  function u32(value: number) { view.setUint32(pos, value, true); pos += 4; }
  function append(data: Uint8Array) { bytes.set(data, pos); pos += data.length; }

  function header(entry: typeof entries[number], central: boolean) {
    u32(central ? 0x02014b50 : 0x04034b50);
    if (central) u16(20);
    u16(20); u16(0); u16(0); // required version, flags, store
    u16(0); u16(33); // fixed DOS timestamp, 1980-01-01
    u32(entry.crc); u32(entry.data.length); u32(entry.data.length);
    u16(entry.name.length); u16(0);
    if (central) {
      u16(0); u16(0); u16(0); u32(0); // comment, disk, attributes
      u32(entry.offset);
    }
    append(entry.name);
  }
  for (const entry of entries) {
    entry.offset = pos;
    header(entry, false);
    append(entry.data);
  }
  const start = pos;
  for (const entry of entries) header(entry, true);
  const length = pos - start;
  u32(0x06054b50); u16(0); u16(0);
  u16(entries.length); u16(entries.length);
  u32(length); u32(start); u16(0);
  return bytes.buffer;
}

const xml = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>';
const contentTypes = xml + '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">' +
  '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>' +
  '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>' +
  '</Types>';
const relationships = xml + '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' +
  '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>' +
  '</Relationships>';

function wordText(value: string) {
  // XML 1.0 permits tabs, newlines and Unicode scalar values except U+FFFE/FFFF.
  const clean = value.replace(/[^\t\n\r\u0020-\uD7FF\uE000-\uFFFD\u{10000}-\u{10FFFF}]/gu, "\uFFFD")
    .replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
  const open = '<w:t xml:space="preserve">';
  return open + clean.replace(/\n/g, "</w:t><w:br/>" + open).replace(/\t/g, "</w:t><w:tab/>" + open) + "</w:t>";
}

function paragraph(text: string, size: number, color: string, after: number, heading = false) {
  return "<w:p><w:pPr>" + (heading ? "<w:keepNext/>" : "") +
    '<w:spacing w:after="' + after + '" w:line="320" w:lineRule="auto"/></w:pPr>' +
    '<w:r><w:rPr><w:rFonts w:ascii="Calibri" w:hAnsi="Calibri" w:eastAsia="Microsoft YaHei"/>' +
    (heading ? "<w:b/>" : "") + '<w:color w:val="' + color + '"/><w:sz w:val="' + size + '"/>' +
    "</w:rPr>" + wordText(text) + "</w:r></w:p>";
}

export function conversationDocx(title: string, summary: string, messages: { label: string; body: string }[]) {
  const document = xml + '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>' +
    paragraph(title, 36, "35293E", 60, true) + paragraph(summary, 20, "62566C", 280) +
    messages.map(({ label, body }) =>
      paragraph(label, 20, "704583", 40, true) + paragraph(body, 22, "27232C", 200)).join("") +
    '<w:sectPr><w:pgSz w:w="11906" w:h="16838"/>' +
    '<w:pgMar w:top="1134" w:right="1247" w:bottom="1134" w:left="1247" w:header="567" w:footer="567" w:gutter="0"/>' +
    "</w:sectPr></w:body></w:document>";
  return new Blob([storedZip({
    "[Content_Types].xml": contentTypes,
    "_rels/.rels": relationships,
    "word/document.xml": document,
  })], { type: "application/vnd.openxmlformats-officedocument.wordprocessingml.document" });
}
