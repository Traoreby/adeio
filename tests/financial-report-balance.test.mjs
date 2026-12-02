import assert from 'node:assert/strict';
import fs from 'node:fs';
import Module from 'node:module';
import { test } from 'node:test';
import ts from 'typescript';

const filename = 'src/lib/financial-report.ts';
const reportModule = new Module(filename);
reportModule._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 },
}).outputText, filename);
const { calculateFinancialReportData, createBlankFinancialReportData, financialReportClosingRows, isFinancialReportData } = reportModule.exports;

for (const { label, expenses, revenues, creditor, debtor, grand } of [
  { label: 'excédent', expenses: '2100', revenues: '36257', creditor: '34157', debtor: '0', grand: '36257' },
  { label: 'déficit', expenses: '36257', revenues: '2100', creditor: '0', debtor: '34157', grand: '36257' },
  { label: 'égalité', expenses: '2100', revenues: '2100', creditor: '0', debtor: '0', grand: '2100' },
  { label: 'décimales exactes', expenses: '0.10', revenues: '0.30', creditor: '0.2', debtor: '0', grand: '0.3' },
]) {
  test(`Équilibre du bilan : ${label}`, () => {
    const source = createBlankFinancialReportData();
    source.emplois.sections[0].rows[0].amount = expenses;
    source.ressources.sections[0].rows[0].amount = revenues;
    const snapshot = structuredClone(source);
    const result = calculateFinancialReportData(source);
    assert.deepEqual(financialReportClosingRows(result.emplois).slice(1).map(({ label, amount }) => [label, amount]),
      [['SOLDE CRÉDITEUR', creditor], ['TOTAL GÉNÉRAL', grand]]);
    assert.deepEqual(financialReportClosingRows(result.ressources).slice(1).map(({ label, amount }) => [label, amount]),
      [['SOLDE DÉBITEUR', debtor], ['TOTAL GÉNÉRAL', grand]]);
    assert.equal(isFinancialReportData(result), true);
    assert.deepEqual(calculateFinancialReportData(result), result);
    assert.deepEqual(source, snapshot);
  });
}

test('Les instantanés historiques gardent uniquement leur total enregistré', () => {
  const oldSnapshot = createBlankFinancialReportData();
  oldSnapshot.emplois.total.amount = '2100';
  assert.equal(isFinancialReportData(oldSnapshot), true);
  assert.deepEqual(financialReportClosingRows(oldSnapshot.emplois), [oldSnapshot.emplois.total]);
});
