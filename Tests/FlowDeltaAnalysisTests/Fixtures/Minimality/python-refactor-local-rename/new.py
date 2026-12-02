def summarize(rows, threshold):
    names = []
    for row in rows:
        if row.score > threshold:
            names.append(row.name)
    return ", ".join(names)
