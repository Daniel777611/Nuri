"""Render only the selected plan snapshot. No family profile, conversation or remote images."""
from io import BytesIO
from math import ceil
from unicodedata import east_asian_width


def _label(version: int) -> str:
    return f"NURI   /   v{version}     ·     家庭方案   /   Family plan"


def _print_text(text: str) -> str:
    # python-docx counts CR and LF as separate breaks. Keep one physical
    # line break per source line in both files, without editing the saved plan.
    return text.replace("\r\n", "\n").replace("\r", "\n")


def _line_count(text: str, span: int) -> int:
    return sum(max(1, ceil(sum(2 if east_asian_width(c) in "WFA" else 1 for c in line) / span))
               for line in text.expandtabs(4).split("\n"))


def word(plan, version: int) -> bytes:
    from docx import Document
    from docx.enum.section import WD_ORIENT
    from docx.oxml import OxmlElement
    from docx.oxml.ns import qn
    from docx.shared import Mm, Pt, RGBColor

    doc = Document()
    section = doc.sections[0]
    wide = len(plan.columns) > 4
    section.orientation = WD_ORIENT.LANDSCAPE if wide else WD_ORIENT.PORTRAIT
    section.page_width, section.page_height = (Mm(297), Mm(210)) if wide else (Mm(210), Mm(297))
    section.left_margin = section.right_margin = Mm(15)
    section.top_margin = section.bottom_margin = Mm(18)
    doc.styles["Normal"].font.size = Pt(11)
    section.header.paragraphs[0].text = _label(version)
    doc.add_heading(_print_text(plan.title), 0)
    table = doc.add_table(rows=0, cols=len(plan.columns))
    table.style = "Table Grid"
    table.autofit = False
    for index, values in enumerate([plan.columns, *plan.rows]):
        row = table.add_row()
        if not index:
            row._tr.get_or_add_trPr().append(OxmlElement("w:tblHeader"))
        for cell, text in zip(row.cells, values):
            cell.text = _print_text(text)
            if index % 2 == 0:
                shade = OxmlElement("w:shd")
                shade.set(qn("w:fill"), "534493" if not index else "F3F0FC")
                cell._tc.get_or_add_tcPr().append(shade)
            if not index:
                for run in cell.paragraphs[0].runs:
                    run.bold = True
                    run.font.color.rgb = RGBColor.from_string("FFFFFF")
    doc.add_paragraph()
    for note in plan.notes:
        doc.add_paragraph(_print_text(note), style="List Bullet")
    out = BytesIO()
    doc.save(out)
    return out.getvalue()


def excel(plan, version: int) -> bytes:
    from openpyxl import Workbook
    from openpyxl.styles import Alignment, Font, PatternFill
    from openpyxl.utils import get_column_letter

    wb = Workbook()
    sheet = wb.active
    sheet.title = "NURI"
    sheet.freeze_panes = "A3"
    sheet.sheet_view.showGridLines = False
    sheet.page_setup.paperSize = sheet.PAPERSIZE_A4
    sheet.page_setup.orientation = "landscape" if len(plan.columns) > 4 else "portrait"
    sheet.page_setup.fitToWidth = 1
    sheet.page_setup.fitToHeight = 0
    sheet.sheet_properties.pageSetUpPr.fitToPage = True
    sheet.print_title_rows = "1:2"
    sheet.oddFooter.center.text = _label(version)
    cols = len(plan.columns)
    widths = []
    for i, column in enumerate(zip(plan.columns, *plan.rows), 1):
        # Excel caps row heights. Widen only columns whose wrapped text
        # would otherwise run past the cap, retaining the A4 page fit.
        width = min(40, 144 // cols)
        for value in column:
            value = _print_text(value)
            while width < 40 and _line_count(value, width - 3) > 20:
                width += 2
            width = min(width, 40)
        widths.append(width)
        sheet.column_dimensions[get_column_letter(i)].width = width

    def write(index, values, merged=False):
        if merged:
            sheet.merge_cells(start_row=index, end_row=index, start_column=1, end_column=cols)
        lines = 1
        for i, text in enumerate(values, 1):
            text = _print_text(text)
            cell = sheet.cell(index, i, text)
            # Excel treats '=' and error literals as active values unless explicitly typed.
            cell.data_type = "s"
            cell.alignment = Alignment(wrap_text=True, vertical="center")
            cell.font = Font(size=15 if index == 1 else 11, bold=index <= 2,
                             color="FFFFFF" if index <= 2 else "302B48")
            fill = "534493" if index <= 2 else ("F3F0FC" if index % 2 else "FFFFFF")
            cell.fill = PatternFill("solid", fgColor=fill)
            span = sum(widths) - 3 * cols if merged else widths[i - 1] - 3
            lines = max(lines, _line_count(text, span))
        sheet.row_dimensions[index].height = min(405, 15 + lines * (23 if index == 1 else 18))

    write(1, [plan.title], True)
    write(2, plan.columns)
    for i, row in enumerate(plan.rows, 3):
        write(i, row)
    for i, note in enumerate(plan.notes, len(plan.rows) + 3):
        write(i, [note], True)
    out = BytesIO()
    wb.save(out)
    return out.getvalue()
