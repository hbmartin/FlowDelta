def charge(account, amount):
    if amount <= 0:
        raise ValueError("amount must be positive")
    fee = amount * 0.02
    account.debit(amount + fee)
    return fee
