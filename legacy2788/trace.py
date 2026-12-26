from freefall.commands import MAX_TYPE_CHARS, parse_line
from freefall.providers.gemini_computer_use import action_to_lines

for tail in ("\r\nnext", "\r\n\nnext", "\r\n", "\nnext"):
    text = "x" * (MAX_TYPE_CHARS - 1) + tail
    lines = action_to_lines("type", {"text":text,"press_enter":True}, width=1280,height=800)
    assert lines.pop() == "press return"
    result = "".join(parse_line(line).args["text"] for line in lines)
    print("Tail",repr(tail),"| newlines",result.count("\n"),
          "| correct",result==text.replace("\r\n","\n"),"| explicit Return",1)
