from first import Widget
def branch_constructor(item: Widget, flag):
    from other import Widget
    if flag:
        item = Widget()
    return item.hit()

def join_control(item: Widget, flag):
    if flag:
        item = Widget()
    return item.hit()
