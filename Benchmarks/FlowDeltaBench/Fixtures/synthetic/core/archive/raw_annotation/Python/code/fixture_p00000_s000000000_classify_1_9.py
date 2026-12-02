def classify(values, limit):
    total = 0
    count = 0
    for value in values:
        if value > limit:
            total += value
        count += 1
    result = total / count if count else 0
    return result
