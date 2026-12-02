def charge(account, amount):
    fee = amount * 0.02
    account.debit(amount + fee)
    return fee
