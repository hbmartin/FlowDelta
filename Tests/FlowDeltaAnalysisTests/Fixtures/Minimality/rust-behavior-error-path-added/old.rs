pub fn charge(account: &mut Account, amount: u64) -> Result<u64, PaymentError> {
    let fee = amount / 50;
    account.debit(amount + fee);
    Ok(fee)
}
