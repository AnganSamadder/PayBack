# Split an expense on iOS

Use **+** to choose a friend, several friends, or a group. Enter a USD total, choose who paid, and describe each person's share. Review the amounts and any remainder. **Use split** fills in the expense. **Save** is the only action that shares it.

For an itemized bill, choose **+ → Split a receipt**. Select a photo, paste order text, or type the items. Check the title, date, items, tax, tip, discount, and total before assigning people. The shared expense contains the approved title, date, total, payer, participants, and shares. PayBack discards the receipt, item assignments, and instructions when you close the flow. Keep the original if you need it later.

## How it works

- Simple instructions run through local rules. For other wording, PayBack can use Apple's on-device Foundation Models framework when available. A fresh session sees the instruction and the item labels it mentions. The app resolves names against the selected people, checks the result, and calculates every cent. The review identifies which path produced the proposal.
- Use **Amounts** or assign receipt items manually if the device model is unavailable or a name is ambiguous. Change the payer in the picker. A description cannot silently switch the payer.
- Photo recognition uses Vision. Check the recognized lines against the original, particularly quantities, discounts, and tips. The app accepts USD and does no currency conversion.
- This feature needs no bank connection, new hosted service, or model key. The normal signed-in expense save still uses the existing backend. Cancelling a proposal creates no expense or direct ledger.

## Reproduce with sample data

Generate the project with XcodeGen and run a Debug iOS Simulator build with the launch argument `--expense-assistant-demo`. Check for **Sample data · Local only**. Relaunching clears the sample. Add `--split-rules-only` to rehearse fallback without changing device settings. To test interruption, add `--slow-sample-save`. The sample holds the save for eight seconds while Cancel, Save and edits are disabled. None of these flags enable a fixture on a physical device or in Release.

| Try                                                                                                                                               | Check                                                                                                                               |
| ------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------- |
| Alex paid a $43.87 train fare. Enter “My share is $30” and then “I owe Alex the full $43.87.”                                                     | First review shows $30 owed. The correction leaves Alex with a $0 share. Save and reopen from Activity to verify the direction.     |
| You paid $187.51 for Dinner club. Enter “Alex and Maya owe $100 each. Split the rest between Jordan and me.” Change $100 to $38.75.               | The first attempt is $12.49 over. The correction gives you $55.01, Jordan $55, and Alex and Maya $38.75 each. You get back $132.50. |
| Paste the receipt below. Choose Weekend crew and Alex as payer. Enter “Alex got tacos, Maya got ramen, I had tea, and everyone shared dumplings.” | Check the adjustments and $0 remaining. You owe $9.79, Maya owes $23.69, and Alex's own share is $26.41.                            |

```text
Corner Cafe
2026-12-12
Tacos $18.75
Ramen $16.50
Dumplings $9.25
Tea $5.00
Tax $4.39
Tip $9.00
Discount -$3.00
Total $59.89
```

Reopen the dinner from Activity and mark all three repayments. Check that the balance returns to zero and both the group and expense show Settled. The payer’s own row must never require a repayment.

To exercise the model on a device that reports it available, omit `--split-rules-only`. On the train fare try “Alex’s portion is $13.87, mine is $30.” Look for **On-device AI** above the shares. A result labeled **From your description** came from the local rules. Both paths require review.
