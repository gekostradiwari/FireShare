import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_client/core/docs/xlsx/xlsx_formula.dart';
import 'package:flutter_client/core/docs/xlsx/xlsx_model.dart';

/// Risolutore di test: un foglio finto in memoria, A1="riga,colonna" tramite
/// una mappa (row,col) -> XlsxValue.
XlsxValue Function(int, int) _resolverFrom(Map<(int, int), XlsxValue> cells) {
  return (row, col) => cells[(row, col)] ?? const XlsxValue.number(0);
}

void main() {
  group('aritmetica e precedenza', () {
    test('precedenza standard + e *', () {
      final v = evaluateXlsxFormula('1+2*3', _resolverFrom({}));
      expect(v.displayText, '7');
    });

    test('le parentesi cambiano la precedenza', () {
      final v = evaluateXlsxFormula('(1+2)*3', _resolverFrom({}));
      expect(v.displayText, '9');
    });

    test('la potenza associa a destra', () {
      // 3^2 = 9, 2^9 = 512
      final v = evaluateXlsxFormula('2^3^2', _resolverFrom({}));
      expect(v.displayText, '512');
    });

    test('il meno unario, come in Excel, si applica PRIMA della potenza', () {
      // In Excel "=-2^2" vale 4 (il segno si applica prima dell'elevamento a
      // potenza), non -4 come nella convenzione matematica comune: è una
      // delle stranezze note di Excel, e il nostro motore la replica.
      final v = evaluateXlsxFormula('-2^2', _resolverFrom({}));
      expect(v.displayText, '4');
    });

    test('divisione per zero', () {
      final v = evaluateXlsxFormula('5/0', _resolverFrom({}));
      expect(v.isError, isTrue);
      expect(v.errorCode, '#DIV/0!');
    });

    test('concatenazione di testo con &', () {
      final v = evaluateXlsxFormula('"ciao" & " " & "mondo"', _resolverFrom({}));
      expect(v.displayText, 'ciao mondo');
    });

    test('confronti', () {
      expect(evaluateXlsxFormula('1<2', _resolverFrom({})).displayText, 'VERO');
      expect(evaluateXlsxFormula('2<=2', _resolverFrom({})).displayText, 'VERO');
      expect(evaluateXlsxFormula('3<>3', _resolverFrom({})).displayText, 'FALSO');
    });
  });

  group('riferimenti e intervalli', () {
    test('riferimento a cella singola', () {
      final resolver = _resolverFrom({(0, 0): const XlsxValue.number(10)});
      final v = evaluateXlsxFormula('A1+5', resolver);
      expect(v.displayText, '15');
    });

    test('riferimento assoluto \$A\$1 si legge come A1', () {
      final resolver = _resolverFrom({(0, 0): const XlsxValue.number(7)});
      final v = evaluateXlsxFormula('\$A\$1*2', resolver);
      expect(v.displayText, '14');
    });

    test('SUM su un intervallo', () {
      final resolver = _resolverFrom({
        (0, 0): const XlsxValue.number(1), // A1
        (1, 0): const XlsxValue.number(2), // A2
        (2, 0): const XlsxValue.number(3), // A3
      });
      final v = evaluateXlsxFormula('SUM(A1:A3)', resolver);
      expect(v.displayText, '6');
    });

    test('AVERAGE ignora le celle di testo in un intervallo', () {
      final resolver = _resolverFrom({
        (0, 0): const XlsxValue.number(10),
        (1, 0): const XlsxValue.text('n/d'),
        (2, 0): const XlsxValue.number(20),
      });
      final v = evaluateXlsxFormula('AVERAGE(A1:A3)', resolver);
      expect(v.displayText, '15');
    });
  });

  group('funzioni', () {
    test('IF con e senza ramo else', () {
      expect(evaluateXlsxFormula('IF(1<2,"sì","no")', _resolverFrom({})).displayText, 'sì');
      expect(evaluateXlsxFormula('IF(1>2,"sì","no")', _resolverFrom({})).displayText, 'no');
    });

    test('AND/OR/NOT', () {
      expect(evaluateXlsxFormula('AND(TRUE,1=1)', _resolverFrom({})).displayText, 'VERO');
      expect(evaluateXlsxFormula('OR(FALSE,1=2)', _resolverFrom({})).displayText, 'FALSO');
      expect(evaluateXlsxFormula('NOT(FALSE)', _resolverFrom({})).displayText, 'VERO');
    });

    test('ROUND/ABS', () {
      expect(evaluateXlsxFormula('ROUND(3.14159,2)', _resolverFrom({})).displayText, '3.14');
      expect(evaluateXlsxFormula('ABS(-5)', _resolverFrom({})).displayText, '5');
    });

    test('CONCATENATE/UPPER/LOWER/LEN', () {
      expect(evaluateXlsxFormula('CONCATENATE("a","b","c")', _resolverFrom({})).displayText, 'abc');
      expect(evaluateXlsxFormula('UPPER("ciao")', _resolverFrom({})).displayText, 'CIAO');
      expect(evaluateXlsxFormula('LOWER("CIAO")', _resolverFrom({})).displayText, 'ciao');
      expect(evaluateXlsxFormula('LEN("ciao")', _resolverFrom({})).displayText, '4');
    });
  });

  group('errori, senza mai lanciare eccezioni', () {
    test('funzione sconosciuta -> #NAME?', () {
      final v = evaluateXlsxFormula('PIPPO(1,2)', _resolverFrom({}));
      expect(v.isError, isTrue);
      expect(v.errorCode, '#NAME?');
    });

    test('sintassi non valida -> #NAME? (mai un\'eccezione)', () {
      final v = evaluateXlsxFormula('1+*2', _resolverFrom({}));
      expect(v.isError, isTrue);
      expect(v.errorCode, '#NAME?');
    });

    test('somma con una cella di testo -> #VALUE!', () {
      final resolver = _resolverFrom({(0, 0): const XlsxValue.text('abc')});
      final v = evaluateXlsxFormula('A1+1', resolver);
      expect(v.isError, isTrue);
      expect(v.errorCode, '#VALUE!');
    });
  });

  group('ricalcolo di un intero foglio', () {
    test('una formula che dipende da un\'altra formula si ricalcola correttamente', () {
      final sheet = XlsxSheet('Foglio1');
      sheet.setCell(0, 0, XlsxCell.number(5)); // A1 = 5
      sheet.setCell(0, 1, XlsxCell.formulaCell('A1*2')); // B1 = A1*2
      sheet.setCell(0, 2, XlsxCell.formulaCell('SUM(A1:B1)')); // C1 = SUM(A1:B1)

      recalculateXlsxSheet(sheet);

      expect(sheet.cellAt(0, 1).cachedValue, 10.0);
      expect(sheet.cellAt(0, 2).cachedValue, 15.0);
    });

    test('un riferimento circolare diretto viene rilevato, non manda in loop', () {
      final sheet = XlsxSheet('Foglio1');
      sheet.setCell(0, 0, XlsxCell.formulaCell('A1+1')); // A1 = A1+1

      recalculateXlsxSheet(sheet);

      expect(sheet.cellAt(0, 0).cachedValue, '#CIRC!');
    });

    test('un riferimento circolare indiretto (A1->B1->A1) viene rilevato', () {
      final sheet = XlsxSheet('Foglio1');
      sheet.setCell(0, 0, XlsxCell.formulaCell('B1+1')); // A1 = B1+1
      sheet.setCell(0, 1, XlsxCell.formulaCell('A1+1')); // B1 = A1+1

      recalculateXlsxSheet(sheet);

      expect(sheet.cellAt(0, 0).cachedValue, '#CIRC!');
      expect(sheet.cellAt(0, 1).cachedValue, '#CIRC!');
    });

    test('una cella vuota vale 0 nei calcoli, come in Excel', () {
      final sheet = XlsxSheet('Foglio1');
      sheet.setCell(0, 1, XlsxCell.formulaCell('A1+10')); // B1 = A1+10, A1 non esiste

      recalculateXlsxSheet(sheet);

      expect(sheet.cellAt(0, 1).cachedValue, 10.0);
    });
  });
}
