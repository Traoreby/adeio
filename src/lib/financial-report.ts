export type FinancialReportCell = {
  label: string;
  quantity: string;
  unitPrice: string;
  amount: string;
  percent: string;
};

export type FinancialReportSection = {
  key: string;
  title: string;
  rows: FinancialReportCell[];
  subtotal: FinancialReportCell;
};

export type FinancialReportSide = {
  sections: FinancialReportSection[];
  total: FinancialReportCell;
  balance?: FinancialReportCell;
  grandTotal?: FinancialReportCell;
};

export type FinancialReportData = {
  emplois: FinancialReportSide;
  ressources: FinancialReportSide;
};

export const FINANCIAL_REPORT_SECTIONS = {
  emplois: [
    "Dépenses mensuelles",
    "Charges d'activités et d'actions",
    "Projets",
    "Autofinancement",
    "Créances",
    "Dépenses diverses",
  ],
  ressources: [
    "Solde antérieur",
    "Cotisations mensuelles",
    "Produits d'activités et d'actions",
    "Projets",
    "Autofinancement",
    "Recouvrement de créances",
    "Recettes diverses",
  ],
} as const;

function emptyCell(label = ""): FinancialReportCell {
  return { label, quantity: "", unitPrice: "", amount: "", percent: "" };
}

export function createBlankFinancialReportData(): FinancialReportData {
  return {
    emplois: {
      sections: FINANCIAL_REPORT_SECTIONS.emplois.map((title, index) => ({
        key: `emploi-${index + 1}`,
        title,
        rows: [emptyCell(), emptyCell(), emptyCell()],
        subtotal: emptyCell(`Sous-total ${title}`),
      })),
      total: emptyCell("TOTAL EMPLOIS"),
    },
    ressources: {
      sections: FINANCIAL_REPORT_SECTIONS.ressources.map((title, index) => ({
        key: `ressource-${index + 1}`,
        title,
        rows: [emptyCell(), emptyCell(), emptyCell()],
        subtotal: emptyCell(`Sous-total ${title}`),
      })),
      total: emptyCell("TOTAL RESSOURCES"),
    },
  };
}

function amountToMinorUnits(value: string): bigint {
  if (!/^-?\d{1,14}(?:\.\d{1,2})?$/.test(value)) return BigInt(0);
  const negative = value.startsWith("-");
  const [whole, fraction = ""] = (negative ? value.slice(1) : value).split(".");
  const amount = BigInt(whole) * BigInt(100) + BigInt(fraction.padEnd(2, "0"));
  return negative ? -amount : amount;
}

function formatMinorUnits(value: bigint): string {
  const whole = value / BigInt(100);
  const fraction = String(value % BigInt(100)).padStart(2, "0").replace(/0+$/, "");
  return fraction ? `${whole}.${fraction}` : String(whole);
}

function percentageOf(value: bigint, total: bigint): string {
  if (total === BigInt(0)) return "";
  const zero = BigInt(0);
  const negative = (value < zero) !== (total < zero);
  const numerator = value < zero ? -value : value;
  const denominator = total < zero ? -total : total;
  const hundredths = (numerator * BigInt(10_000) + denominator / BigInt(2)) / denominator;
  const amount = Number(hundredths) / 100;
  const formatted = amount.toFixed(2).replace(/\.?0+$/, "");
  return negative && amount !== 0 ? `-${formatted}` : formatted;
}

/** Rebuild all computed report values from manually entered line amounts. */
export function calculateFinancialReportData(data: FinancialReportData): FinancialReportData {
  const result = structuredClone(data);
  const totals = { emplois: BigInt(0), ressources: BigInt(0) };
  for (const sideName of ["emplois", "ressources"] as const) {
    const side = result[sideName];
    const sectionTotals = side.sections.map((section) => section.rows.reduce(
      (sum, row) => sum + amountToMinorUnits(row.amount), BigInt(0),
    ));
    const sideTotal = sectionTotals.reduce((sum, amount) => sum + amount, BigInt(0));
    totals[sideName] = sideTotal;

    side.sections.forEach((section, sectionIndex) => {
      section.rows.forEach((row) => {
        row.percent = percentageOf(amountToMinorUnits(row.amount), sideTotal);
      });
      section.subtotal = {
        label: "SOUS-TOTAL",
        quantity: "",
        unitPrice: "",
        amount: formatMinorUnits(sectionTotals[sectionIndex]),
        percent: percentageOf(sectionTotals[sectionIndex], sideTotal),
      };
    });

    side.total = {
      label: `TOTAL ${sideName.toUpperCase()}`,
      quantity: "",
      unitPrice: "",
      amount: formatMinorUnits(sideTotal),
      percent: sideTotal === BigInt(0) ? "" : "100",
    };
  }
  const zero = BigInt(0);
  const difference = totals.ressources - totals.emplois;
  const creditor = difference > zero ? difference : zero;
  const debtor = difference < zero ? -difference : zero;
  result.emplois.balance = { ...emptyCell("SOLDE CRÉDITEUR"), amount: formatMinorUnits(creditor) };
  result.ressources.balance = { ...emptyCell("SOLDE DÉBITEUR"), amount: formatMinorUnits(debtor) };
  result.emplois.grandTotal = { ...emptyCell("TOTAL GÉNÉRAL"), amount: formatMinorUnits(totals.emplois + creditor) };
  result.ressources.grandTotal = { ...emptyCell("TOTAL GÉNÉRAL"), amount: formatMinorUnits(totals.ressources + debtor) };
  return result;
}

/** Old published snapshots contain only the initial total. */
export function financialReportClosingRows(side: FinancialReportSide): FinancialReportCell[] {
  return [side.total, ...(side.balance && side.grandTotal ? [side.balance, side.grandTotal] : [])];
}

export function financialReportTitle(start: string, end: string) {
  const display = (value: string) => {
    const [year, month, day] = value.split("-");
    return `${day}/${month}/${year}`;
  };
  return `RAPPORT FINANCIER ${display(start)} AU ${display(end)}`;
}

export function financialReportRubricLabel(side: "emplois" | "ressources", index: number, title: string) {
  if (side === "ressources") return index === 0 ? title : `${index}. ${title}`;
  return `${index + 1}. ${title}`;
}

export function reportCellHasValue(cell: FinancialReportCell) {
  return Boolean(cell.label || cell.quantity || cell.unitPrice || cell.amount || cell.percent);
}

export function isFinancialReportData(value: unknown): value is FinancialReportData {
  if (!value || typeof value !== "object") return false;
  const data = value as Partial<FinancialReportData>;
  for (const sideName of ["emplois", "ressources"] as const) {
    const side = data[sideName];
    if (!side || !Array.isArray(side.sections) || !isReportCell(side.total)) return false;
    if ((side.balance !== undefined || side.grandTotal !== undefined) &&
        (!isReportCell(side.balance) || !isReportCell(side.grandTotal))) return false;
    if (!side.sections.every((section) => typeof section.key === "string" && typeof section.title === "string"
      && Array.isArray(section.rows) && section.rows.every(isReportCell) && isReportCell(section.subtotal))) return false;
  }
  return true;
}

function isReportCell(value: unknown): value is FinancialReportCell {
  if (!value || typeof value !== "object") return false;
  const cell = value as Partial<FinancialReportCell>;
  return [cell.label, cell.quantity, cell.unitPrice, cell.amount, cell.percent].every((item) => typeof item === "string");
}
