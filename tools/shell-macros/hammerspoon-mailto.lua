-- mailto: links copy the address to the clipboard instead of opening Mail
hs.urlevent.mailtoCallback = function(scheme, host, params, fullURL)
  local addr = fullURL:gsub("^mailto:", ""):gsub("%?.*$", "")
  addr = addr:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
  hs.pasteboard.setContents(addr)
  hs.alert.show("Copied " .. addr)
end
hs.urlevent.setDefaultHandler("mailto")
