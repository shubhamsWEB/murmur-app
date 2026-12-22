---
name: grids-and-puzzles
description: Filling a grid quickly - a Sudoku, crossword or other puzzle board, a spreadsheet, a table of fields - by working out every answer first and entering a whole row per step, not one cell per step.
triggers: [sudoku, crossword, puzzle, grid, board, cells, cell, spreadsheet, table, rows, columns, nonogram, kakuro]
---

# Grids and puzzles

1. Read the board once: read_screen (or read_whole_page in a browser). Write the grid down in a note, row by row,
   with 0 for an empty cell. Don't look again before you have the answer.
2. Work out the whole answer before entering anything. For a Sudoku, run_command with a short Python solver on the
   grid you wrote down. Check that its answer keeps every given number.
3. Enter it a row at a time, with one do_steps per row: for each empty cell, its click (its [n] from read_screen)
   and then its digit, e.g. "click 65\nkeys 3\nclick 67\nkeys 6". If the page moves between cells with arrow keys,
   one keys sequence does the row instead: "right 3 right 6 4 right" (a given cell gets only `right`). Don't click
   the number pad when typing the digit works.
4. After each row, check once (read_screen) that the row reads as it should. If it doesn't, fix only the wrong cells.
   Never take a screenshot or look after every cell: that is what makes it slow.
5. If arrow keys don't move the selection, click each empty cell and type its digit, still from the answer you
   worked out, and still checking once per row.
6. When the last row is in, say it's done in one short line.
