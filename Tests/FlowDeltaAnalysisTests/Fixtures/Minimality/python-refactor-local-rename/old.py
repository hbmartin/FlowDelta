def summarize(rows, threshold):
    result = []
    for row in rows:
        if row.score > threshold:
            result.append(row.name)
    return ", ".join(result)
