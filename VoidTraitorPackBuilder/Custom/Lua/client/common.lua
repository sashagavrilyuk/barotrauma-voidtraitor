if SERVER then return {} end

local packPath = ...
local Common = {}
local originalTextScales = setmetatable({}, { __mode = "k" })
local growingRowMinimums = setmetatable({}, { __mode = "k" })

function Common.SetAutoScaleText(block, scale)
    if block == nil then return end
    originalTextScales[block] = scale
    block.TextScale = scale
    block.AutoScaleHorizontal = true
end

function Common.RestoreAutoScaledText(root)
    for component in root.GetAllChildren() do
        local original = originalTextScales[component]
        if original ~= nil and (component.AutoScaleHorizontal or component.AutoScaleVertical) then
            component.TextScale = original
        end
    end
end

function Common.CreateLayout(parent, width, height, anchor, isHorizontal, childAnchor)
    local layout = GUI.LayoutGroup(Common.CreateRect(width, height, parent, anchor),
        isHorizontal == true, childAnchor or GUI.Anchor.TopLeft)
    layout.RelativeSpacing = 0.006
    return layout
end

function Common.CreateFlexibleButton(rect, label, alignment)
    local button = GUI.Button(rect, label, alignment or GUI.Alignment.Center, "GUIButtonFreeScale")
    button.RectTransform.MaxSize = Point(2147483647, Common.SafeIntScale(48))
    Common.SetAutoScaleText(button.TextBlock, 1)
    return button
end

-- VoidTraitor sizes are in 1920x1080 pixels. Below 1080p GUI.Scale shrinks but fonts don't
-- (they change in resolution steps), so scale by whichever is larger to keep text from overflowing.
-- Use GUI.IntScale only to line up with vanilla HUD elements.
local DESIGN_LINE_HEIGHT = 18

function Common.SafeIntScale(value)
    return math.floor(value * math.max(GUI.Scale, GUI.Style.Font.LineHeight / DESIGN_LINE_HEIGHT))
end

-- Window layout: rows keep their natural height (from the vanilla style or the font) and only rows
-- without a fixed height (lists, text areas) share the space left over. With GUILayoutGroup.Stretch,
-- children with MinSize = MaxSize keep their height and the others are stretched.

function Common.GetGap()
    return math.floor(GUI.Style.Font.LineHeight * 0.35)
end

-- The window frame border scales with GUI.Scale, so its margin does too.
function Common.GetWindowPadding()
    return GUI.IntScale(12)
end

function Common.GetStyleHeight(styleName)
    return GUI.Style.GetComponentStyle(styleName).Height
end

function Common.GetTextHeight(font, scale)
    return math.ceil(font.LineHeight * (scale or 1))
end

function Common.SetFixedHeight(component, height)
    component.RectTransform.MinSize = Point(0, height)
    component.RectTransform.MaxSize = Point(2147483647, height)
end

function Common.SetFixedWidth(component, width)
    component.RectTransform.MinSize = Point(width, 0)
    component.RectTransform.MaxSize = Point(width, 2147483647)
end

-- Sets the height to one line of the block's text.
function Common.FitHeightToText(block)
    Common.SetFixedHeight(block, Common.GetTextHeight(block.Font, block.TextScale))
end

-- Space between stacked buttons keeps the 2560x1440 proportion (6 px for 45 px buttons).
function Common.GetButtonSpacing()
    return math.floor(Common.GetStyleHeight("GUIButton") * 6 / 45 + 0.5)
end

-- The height comes from the vanilla GUIButton style.
function Common.CreateButton(parent, width, label, anchor)
    local button = GUI.Button(Common.CreateRect(width, 1, parent, anchor), label or "", GUI.Alignment.Center, "GUIButton")
    Common.SetAutoScaleText(button.TextBlock, 1)
    return button
end

-- Rows go into the returned layout; it keeps a fixed margin from the window frame.
-- The second result is the outer layout, for Common.GetMinimumHeight.
function Common.CreateWindowContent(panel)
    local padding = Common.GetWindowPadding()
    local function spacer(parent, isHorizontal)
        local frame = GUI.Frame(Common.CreateRect(1, 1, parent), nil)
        frame.Color = Color(0, 0, 0, 0)
        frame.CanBeFocused = false
        if isHorizontal then Common.SetFixedWidth(frame, padding) else Common.SetFixedHeight(frame, padding) end
    end

    local outer = GUI.LayoutGroup(Common.CreateRect(1, 1, panel, GUI.Anchor.Center), false)
    outer.Stretch = true
    spacer(outer, false)
    local middle = GUI.LayoutGroup(Common.CreateRect(1, 1, outer), true)
    middle.Stretch = true
    spacer(middle, true)
    local content = GUI.LayoutGroup(Common.CreateRect(1, 1, middle), false)
    content.Stretch = true
    content.AbsoluteSpacing = Common.GetGap()
    spacer(middle, true)
    spacer(outer, false)
    return content, outer
end

-- Stretch fills the layout exactly only while growing rows have no MinSize, so their minimum is kept
-- here instead. Common.GetMinimumHeight counts it, so the window can't be resized below it.
function Common.SetMinimumHeight(component, height)
    growingRowMinimums[component] = height
end

-- Minimum height: a vertical layout adds up its rows and spacing, a horizontal one takes
-- its tallest child, anything else its own minimum.
function Common.GetMinimumHeight(component)
    local own = math.max(component.RectTransform.MinSize.Y, growingRowMinimums[component] or 0)
    if not LuaUserData.IsTargetType(component, "Barotrauma.GUILayoutGroup") then return own end

    local total, count = 0, 0
    for child in component.RectTransform.Children do
        local childComponent = child.GUIComponent
        if not childComponent.IgnoreLayoutGroups then
            local height = Common.GetMinimumHeight(childComponent)
            count = count + 1
            total = component.IsHorizontal and math.max(total, height) or total + height
        end
    end
    if not component.IsHorizontal and count > 1 then total = total + (count - 1) * component.AbsoluteSpacing end
    return math.max(own, total)
end

function Common.CreateDivider(parent)
    local frame = GUI.Frame(Common.CreateRect(1, 1, parent), nil)
    Common.SetFixedHeight(frame, Common.GetGap())
    frame.Color = Color(0, 0, 0, 0)
    GUI.Image(Common.CreateRect(1, 1, frame, GUI.Anchor.Center), "HorizontalLine")
    return frame
end

function Common.FitWindowWidth(preferredWidth, minimumWidth, margin)
    local screenWidth = Common.GetScreenSize()
    return math.min(math.max(1, screenWidth - (margin or 0) * 2), math.max(preferredWidth, Common.SafeIntScale(minimumWidth)))
end

function Common.FitWindowHeight(preferredHeight, minimumHeight, margin)
    local _, screenHeight = Common.GetScreenSize()
    return math.min(math.max(1, screenHeight - (margin or 0) * 2), math.max(preferredHeight, Common.SafeIntScale(minimumHeight)))
end

function Common.GetScreenSize()
    local width, height = 1920, 1080
    local gameScreen = Game.GameScreen
    local camera = gameScreen ~= nil and gameScreen.Cam or nil
    local resolution = camera ~= nil and camera.Resolution or nil
    if resolution ~= nil then
        width = tonumber(resolution.X) or width
        height = tonumber(resolution.Y) or height
    end
    return width, height
end

function Common.CreateRect(width, height, parent, anchor)
    local parentRect = parent ~= nil and parent.RectTransform or nil
    return GUI.RectTransform(Vector2(width, height), parentRect, anchor)
end

function Common.CreateCanvasRect(x, y, width, height)
    local rectTransform = GUI.RectTransform(
        Point(math.max(1, math.floor(width)), math.max(1, math.floor(height))),
        nil,
        GUI.Anchor.TopLeft
    )
    rectTransform.AbsoluteOffset = Point(math.floor(x), math.floor(y))
    return rectTransform
end

function Common.Clamp(value, minimum, maximum)
    if value < minimum then return minimum end
    if value > maximum then return maximum end
    return value
end

local utf8Lower = {
    ["А"] = "а", ["Б"] = "б", ["В"] = "в", ["Г"] = "г", ["Д"] = "д", ["Е"] = "е", ["Ё"] = "ё",
    ["Ж"] = "ж", ["З"] = "з", ["И"] = "и", ["Й"] = "й", ["К"] = "к", ["Л"] = "л", ["М"] = "м",
    ["Н"] = "н", ["О"] = "о", ["П"] = "п", ["Р"] = "р", ["С"] = "с", ["Т"] = "т", ["У"] = "у",
    ["Ф"] = "ф", ["Х"] = "х", ["Ц"] = "ц", ["Ч"] = "ч", ["Ш"] = "ш", ["Щ"] = "щ", ["Ъ"] = "ъ",
    ["Ы"] = "ы", ["Ь"] = "ь", ["Э"] = "э", ["Ю"] = "ю", ["Я"] = "я",
}

function Common.NormalizeSearchText(value)
    -- Lua patterns work on bytes, so Cyrillic is lowercased by replacing the known
    -- uppercase letters, then ASCII is lowercased as usual.
    local result = tostring(value or "")
    for upper, lower in pairs(utf8Lower) do
        result = string.gsub(result, upper, lower)
    end
    result = string.lower(result)
    return string.gsub(string.gsub(result, "^%s+", ""), "%s+$", "")
end

function Common.GetCharacterById(characterId)
    characterId = math.floor(tonumber(characterId) or 0)
    if characterId <= 0 or characterId > 65535 then return nil end

    local entity = Entity.FindEntityByID(characterId)
    if entity ~= nil and LuaUserData.IsTargetType(entity, "Barotrauma.Character") then
        return entity
    end

    return nil
end

-- The Station role on the ID card a character wears: its job: tag, which the ID console edits, named as the card's
-- tooltip names it. nil without a card or outside Station, where cards carry no such tag.
function Common.GetCardRole(character)
    local card = character ~= nil and character.Inventory ~= nil and character.Inventory.GetItemInLimbSlot(InvSlotType.Card) or nil
    if card == nil then return nil end
    for tag in card.GetTags() do
        if tag.Value:sub(1, 4) == "job:" then
            local title = tag.Value:sub(5)
            return TextManager.ContainsTag("jobname." .. title) and TextManager.Get("jobname." .. title).Value or title
        end
    end
    return nil
end

-- Station heads have emblems of their own in the void traitor pack/UI/jobs/heads.png, one 160 px slot each with the
-- 128 px emblem and the 28 px list icon side by side; the last slot is SS14's "no ID card". Other roles show their
-- job's icon. Icons are grey and drawn in the job's colour, like the game's.
local EMBLEM_SLOTS = { headofpersonnel = 0, headofsecurity = 1, chiefengineer = 2, chiefmedicalofficer = 3,
    researchdirector = 4, quartermaster = 5, noidcard = 6 }
local emblems = {}

local function emblem(slot, small)
    local key = slot * 2 + (small and 1 or 0)
    if emblems[key] == nil then
        local rect = small and Rectangle(slot * 160 + 128, 0, 28, 28) or Rectangle(slot * 160, 0, 128, 128)
        emblems[key] = Sprite(packPath .. "/the void traitor pack/UI/jobs/heads.png", rect, Vector2(0.5, 0.5), 0)
    end
    return emblems[key]
end

-- the icon of a Station role whose job is jobId, nil when neither is known; small for lists
function Common.GetRoleIcon(roleId, jobId, small)
    local slot = roleId ~= "noidcard" and EMBLEM_SLOTS[roleId] or nil
    if slot ~= nil then return emblem(slot, small) end
    if jobId == nil or not JobPrefab.Prefabs.ContainsKey(jobId) then return nil end
    local job = JobPrefab.Get(jobId)
    return small and (job.IconSmall or job.Icon) or job.Icon
end

-- minutes as "5 мин", "2 ч" or "2 ч 5 мин"
function Common.FormatMinutes(minutes)
    local text = Common.Language.Lobby
    local hours = math.floor(minutes / 60)
    if hours == 0 then return string.format(text.StationMinutes, minutes) end
    if minutes % 60 == 0 then return string.format(text.StationHours, hours) end
    return string.format(text.StationHoursMinutes, hours, minutes % 60)
end

-- SS14's department colors, for the Station jobs window and crew list
Common.StationDepartmentColors = {
    command = Color(110, 151, 201, 255),
    security = Color(217, 98, 90, 255),
    engineering = Color(224, 162, 74, 255),
    cargo = Color(185, 132, 84, 255),
    medical = Color(95, 181, 201, 255),
    science = Color(184, 138, 214, 255),
    service = Color(143, 196, 106, 255),
}

function Common.GetNoIdCardIcon(small)
    return emblem(EMBLEM_SLOTS.noidcard, small)
end

local RagdollParams = LuaUserData.CreateStatic("Barotrauma.RagdollParams", true)
LuaUserData.MakeMethodAccessible(Descriptors["Barotrauma.RagdollParams"], "Load", { "Barotrauma.ContentPath", "Barotrauma.Identifier" })
local creatureHeads = {}

local function getAttribute(element, key)
    local value = element ~= nil and element.GetAttributeString(key, "") or ""
    if value ~= "" then return value end
end

-- the ragdoll file as RagdollParams.GetDefaultRagdollParams finds it; its generic getters can't be called from Lua
local function findRagdollFile(prefab)
    local root = prefab.ConfigElement
    local element = root.GetChildElement("ragdolls") or root.GetChildElement("ragdoll")
    local file = getAttribute(element, "path") or getAttribute(element, "file")
    if file ~= nil then return ContentPath.FromRaw(element.ContentPackage, file) end

    local species = prefab.Identifier
    local folderAttribute = getAttribute(element, "folder")
    if not prefab.VariantOf.IsEmpty and (folderAttribute == nil or string.lower(folderAttribute) == "default") then
        species = prefab.GetBaseCharacterSpeciesName(prefab.VariantOf)
    end

    -- the file with the default name, otherwise the first one in the folder
    local folder = RagdollParams.GetFolder(species)
    if not File.DirectoryExists(folder) then return nil end
    local files = File.GetFiles(folder)
    if #files == 0 then return nil end
    table.sort(files, function(a, b) return string.lower(a) < string.lower(b) end)
    local defaultName = string.lower(RagdollParams.GetDefaultFileName(species))
    for _, path in ipairs(files) do
        if string.find(string.lower(path), defaultName, 1, true) then
            file = path
            break
        end
    end
    return ContentPath.FromRaw(CharacterPrefab.FindBySpeciesName(species).ContentPackage, file or files[1])
end

local function loadCreatureHead(species)
    local prefab = CharacterPrefab.FindBySpeciesName(Identifier(species))
    local file = prefab ~= nil and findRagdollFile(prefab) or nil
    if file == nil then return nil end
    local ragdoll = RagdollParams()
    if not ragdoll.Load(file, prefab.Identifier) then return nil end

    local head, main
    for limb in ragdoll.Limbs do
        if limb.Type == LimbType.Head then head = limb end
        if limb.Type == ragdoll.MainLimb then main = limb end
    end
    local limb = head or main
    local spriteParams = limb ~= nil and limb.GetSprite() or nil
    if spriteParams == nil then return nil end

    -- the texture is picked like Limb.GetSpritePath does: the limb's own, then the variant's, then the ragdoll's
    local element = spriteParams.Element
    local root = prefab.ConfigElement
    local isVariant = not prefab.VariantOf.IsEmpty
    local texture, package = getAttribute(element, "texture"), element.ContentPackage
    if texture == nil and isVariant then
        texture, package = getAttribute(root, "texture"), root.ContentPackage
    end
    if texture == nil then
        texture, package = spriteParams.GetTexturePath(), element.ContentPackage
    end
    local path = ContentPath.FromRaw(package, texture).Value
    -- generated characters fill [GENDER] and [HEADID] from their CharacterInfo; such creatures need a configured Icon
    if path == "" or string.find(path, "[", 1, true) then return nil end

    -- variants with smaller textures scale the source rects of their base ragdoll (RagdollParams.TryApplyVariantScale)
    local sourceRectScale = ragdoll.SourceRectScale
    local variantRagdoll = isVariant and (root.GetChildElement("ragdoll") or root.GetChildElement("ragdolls")) or nil
    if variantRagdoll ~= nil and variantRagdoll.GetAttributeFloat("sourcerectscale", 0) > 0 then
        sourceRectScale = variantRagdoll.GetAttributeFloat("sourcerectscale", 0)
    end

    return Sprite(element, "", path, false, sourceRectScale)
end

-- the head sprite of a creature species, or its main limb if it has no head
function Common.GetCreatureHead(species)
    local key = string.lower(species)
    if creatureHeads[key] == nil then
        creatureHeads[key] = loadCreatureHead(species) or false
    end
    return creatureHeads[key] or nil
end

function Common.GetPrefabIconData(iconIdentifier)
    iconIdentifier = tostring(iconIdentifier or "")

    if string.sub(iconIdentifier, 1, 4) == "job:" then
        local prefab = JobPrefab.Get(string.sub(iconIdentifier, 5))
        if prefab == nil then return nil, nil end

        local sprite = prefab.Icon or prefab.IconSmall
        if sprite == nil then return nil, nil end
        return sprite, prefab.UIColor or Color(255, 255, 255, 255)
    elseif string.sub(iconIdentifier, 1, 9) == "creature:" then
        local sprite = Common.GetCreatureHead(string.sub(iconIdentifier, 10))
        if sprite == nil then return nil, nil end
        return sprite, Color(255, 255, 255, 255)
    elseif iconIdentifier ~= "" and iconIdentifier ~= "character" then
        local prefab = ItemPrefab.GetItemPrefab(iconIdentifier)
        if prefab ~= nil then
            if prefab.InventoryIcon ~= nil then
                return prefab.InventoryIcon, prefab.InventoryIconColor
            elseif prefab.Sprite ~= nil then
                return prefab.Sprite, prefab.SpriteColor
            end
        end
    end

    return nil, nil
end

function Common.GetIconData(entry)
    local sprite, color = Common.GetPrefabIconData(entry.Icon)
    if sprite ~= nil then return sprite, color end

    local character = Common.GetCharacterById(entry.CharacterId)
    if character ~= nil and character.AnimController ~= nil and character.AnimController.MainLimb ~= nil then
        local sprite = character.AnimController.MainLimb.ActiveSprite
        if sprite ~= nil then return sprite, Color(255, 255, 255, 255) end
    end

    return nil, nil
end

-- Header row: drag handle with the title, then the close button. The row height follows the title font.
function Common.CreateWindowHeader(content, root, label, tooltip, onClose, options)
    options = options or {}
    local height = Common.GetTextHeight(GUI.Style.SubHeadingFont, 1.5)
    local header = GUI.LayoutGroup(Common.CreateRect(1, 1, content), true, GUI.Anchor.CenterLeft)
    Common.SetFixedHeight(header, height)
    header.Stretch = true
    header.AbsoluteSpacing = Common.GetGap()
    header.CanBeFocused = false

    local drag = GUI.DragHandle(Common.CreateRect(1, 1, header), root.RectTransform, nil)
    local transparent = Color(0, 0, 0, 0)
    drag.Color = transparent
    drag.HoverColor = transparent
    drag.SelectedColor = transparent
    drag.PressedColor = transparent

    local dragRow = GUI.LayoutGroup(Common.CreateRect(1, 1, drag), true, GUI.Anchor.CenterLeft)
    dragRow.Stretch = true
    dragRow.AbsoluteSpacing = Common.GetGap()
    dragRow.CanBeFocused = false
    local indicatorSize = math.floor(height * 0.6)
    local indicator = GUI.Image(GUI.RectTransform(Point(indicatorSize, indicatorSize), dragRow.RectTransform), "GUIDragIndicator")
    indicator.RectTransform.IsFixedSize = true
    indicator.CanBeFocused = false
    local title = Common.CreateText(dragRow, 1, 1, nil,
        label, GUI.Alignment.Left, options.titleScale or 1.00, Color(235, 205, 145, 255), options.wrap == true)
    title.Font = GUI.Style.SubHeadingFont
    Common.SetAutoScaleText(title, options.titleScale or 1.00)
    if options.titleNoFocus then title.CanBeFocused = false end

    local close = GUI.Button(GUI.RectTransform(Point(height, height), header.RectTransform), "", GUI.Alignment.Center, "GUICancelButton")
    close.RectTransform.IsFixedSize = true
    close.ToolTip = tooltip
    close.OnClicked = onClose
    Common.CreateDivider(content)
    return header
end

function Common.CreateIcon(parent, entry, pixelSize)
    local box = GUI.Frame(Common.CreateRect(1, 1, parent, GUI.Anchor.Center), "GUIFrameListBox")
    box.CanBeFocused = false
    box.RectTransform.IsFixedSize = true
    box.RectTransform.MinSize = Point(pixelSize, pixelSize)
    box.RectTransform.MaxSize = Point(pixelSize, pixelSize)

    local sprite, color = Common.GetIconData(entry)
    if sprite == nil then return box end

    local image = GUI.Image(Common.CreateRect(0.82, 0.82, box, GUI.Anchor.Center), sprite, true)
    image.Color = color
    return box
end

function Common.CreateText(parent, width, height, anchor, value, alignment, scale, color, wrap)
    if wrap == nil then wrap = true end
    local block = GUI.TextBlock(Common.CreateRect(width, height, parent, anchor), value or "", nil, nil, alignment or GUI.Alignment.Left, wrap)
    block.TextScale = scale or 1
    originalTextScales[block] = scale or 1
    block.TextColor = color or Color(230, 230, 220, 255)
    return block
end

function Common.RemoveGuiComponent(component)
    if component == nil then return end
    component:RemoveFromGUIUpdateList(true)
    component.Visible = false
    if component.RectTransform ~= nil then component.RectTransform.Parent = nil end
end

-- Handles sit in the window margin, so they never cover the content.
-- Edges run along the whole side up to the corner handles, which resize diagonally.
function Common.AddResizeHandles(panel, topTargets, bottomTargets, sideTargets)
    local thickness = Common.GetWindowPadding()
    local cornerSize = sideTargets ~= nil and thickness * 2 or 0
    local function addEdge(anchor, isHorizontal, indicatorStyle, targets)
        local strip = GUI.LayoutGroup(Common.CreateRect(1, 1, panel, anchor), isHorizontal)
        strip.Stretch = true
        strip.CanBeFocused = false
        local setThickness = isHorizontal and Common.SetFixedHeight or Common.SetFixedWidth
        local setLength = isHorizontal and Common.SetFixedWidth or Common.SetFixedHeight
        setThickness(strip, thickness)
        local function addCornerGap()
            local gap = GUI.Frame(Common.CreateRect(1, 1, strip), nil)
            gap.Color = Color(0, 0, 0, 0)
            gap.CanBeFocused = false
            setLength(gap, cornerSize)
        end
        if cornerSize > 0 then addCornerGap() end
        local handle = GUI.Frame(Common.CreateRect(1, 1, strip), nil)
        handle.Color = Color(0, 0, 0, 0)
        handle.CanBeFocused = true
        local indicator = GUI.Image(Common.CreateRect(isHorizontal and 0.24 or 0.70, isHorizontal and 0.80 or 0.35, handle, GUI.Anchor.Center), indicatorStyle)
        indicator.CanBeFocused = false
        if cornerSize > 0 then addCornerGap() end
        table.insert(targets, handle)
    end
    addEdge(GUI.Anchor.TopCenter, true, "GUIDragIndicatorHorizontal", topTargets)
    addEdge(GUI.Anchor.BottomCenter, true, "GUIDragIndicatorHorizontal", bottomTargets)

    if sideTargets ~= nil then
        addEdge(GUI.Anchor.CenterLeft, false, "GUIDragIndicator", sideTargets.left)
        addEdge(GUI.Anchor.CenterRight, false, "GUIDragIndicator", sideTargets.right)
        sideTargets.corners = {}
        for _, corner in ipairs({
            { "top-left", GUI.Anchor.TopLeft, 0.785398 },
            { "top-right", GUI.Anchor.TopRight, -0.785398 },
            { "bottom-left", GUI.Anchor.BottomLeft, -0.785398 },
            { "bottom-right", GUI.Anchor.BottomRight, 0.785398 },
        }) do
            local handle = GUI.Frame(GUI.RectTransform(Point(thickness * 2, thickness * 2), panel.RectTransform, corner[2]), nil)
            handle.RectTransform.IsFixedSize = true
            handle.Color = Color(0, 0, 0, 0)
            handle.CanBeFocused = true
            local indicator = GUI.Image(Common.CreateRect(0.7, 0.7, handle, GUI.Anchor.Center), "GUIDragIndicatorHorizontal")
            indicator.Rotation = corner[3]
            indicator.CanBeFocused = false
            sideTargets.corners[#sideTargets.corners + 1] = { Edge = corner[1], Handle = handle }
        end
    end
end

function Common.GetResizeEdge(topTargets, bottomTargets, sideTargets)
    local mousePosition = PlayerInput.MousePosition
    if sideTargets ~= nil then
        for _, corner in ipairs(sideTargets.corners) do
            if corner.Handle.Rect.Contains(mousePosition) then return corner.Edge end
        end
    end
    for _, target in ipairs(topTargets) do
        if target ~= nil and target.Rect.Contains(mousePosition) then return "top" end
    end
    for _, target in ipairs(bottomTargets) do
        if target ~= nil and target.Rect.Contains(mousePosition) then return "bottom" end
    end
    if sideTargets ~= nil then
        for _, side in ipairs({ "left", "right" }) do
            for _, target in ipairs(sideTargets[side]) do
                if target.Rect.Contains(mousePosition) then return side end
            end
        end
    end
    return nil
end

-- minimumHeight and sideTargets.minimumWidth are in screen pixels.
function Common.UpdateMenuInteraction(currentMenu, resizeState, topTargets, bottomTargets, minimumHeight, list, menuX, menuY, menuHeight, sideTargets)
    if currentMenu == nil then
        return nil, menuX, menuY, menuHeight
    end

    local mouseDown = PlayerInput.PrimaryMouseButtonDown()
    local mouseHeld = PlayerInput.PrimaryMouseButtonHeld()

    if mouseDown and resizeState == nil then
        local edge = Common.GetResizeEdge(topTargets, bottomTargets, sideTargets)
        if edge ~= nil then
            local rectTransform = currentMenu.RectTransform
            resizeState = {
                Edge = edge,
                MouseX = PlayerInput.MousePosition.X,
                MouseY = PlayerInput.MousePosition.Y,
                Left = currentMenu.Rect.X,
                Right = currentMenu.Rect.Right,
                Width = currentMenu.Rect.Width,
                Top = currentMenu.Rect.Y,
                Bottom = currentMenu.Rect.Bottom,
                Height = currentMenu.Rect.Height,
                NonScaledWidth = rectTransform.NonScaledSize.X,
                NonScaledHeight = rectTransform.NonScaledSize.Y,
                ScreenOffsetX = rectTransform.ScreenSpaceOffset.X,
                ScreenOffsetY = rectTransform.ScreenSpaceOffset.Y,
            }
        end
    end

    if not mouseHeld then
        return nil, menuX, menuY, menuHeight
    end
    if resizeState == nil then
        return nil, menuX, menuY, menuHeight
    end

    local screenWidth, screenHeight = Common.GetScreenSize()
    local margin = Common.SafeIntScale(10)
    minimumHeight = math.min(minimumHeight, screenHeight - 2 * margin)
    local minimumWidth = sideTargets ~= nil and math.min(sideTargets.minimumWidth, screenWidth - 2 * margin) or 0
    local dy = PlayerInput.MousePosition.Y - resizeState.MouseY
    local dx = PlayerInput.MousePosition.X - resizeState.MouseX
    local newHeight, newWidth = resizeState.Height, resizeState.Width
    local newTop, newLeft = resizeState.Top, resizeState.Left

    local edge = resizeState.Edge
    if edge == "top" or edge == "top-left" or edge == "top-right" then
        newTop = Common.Clamp(resizeState.Top + dy, margin, resizeState.Bottom - minimumHeight)
        newHeight = resizeState.Bottom - newTop
    elseif edge == "bottom" or edge == "bottom-left" or edge == "bottom-right" then
        local maximumHeight = math.max(minimumHeight, screenHeight - resizeState.Top - margin)
        newHeight = Common.Clamp(resizeState.Height + dy, minimumHeight, maximumHeight)
    end
    if edge == "left" or edge == "top-left" or edge == "bottom-left" then
        newLeft = Common.Clamp(resizeState.Left + dx, margin, resizeState.Right - minimumWidth)
        newWidth = resizeState.Right - newLeft
    elseif edge == "right" or edge == "top-right" or edge == "bottom-right" then
        newWidth = Common.Clamp(resizeState.Width + dx, minimumWidth, screenWidth - resizeState.Left - margin)
    end

    local rectTransform = currentMenu.RectTransform
    local nonScaledWidth = newWidth ~= resizeState.Width
        and math.max(1, math.floor(newWidth / rectTransform.Scale.X + 0.5)) or resizeState.NonScaledWidth
    local nonScaledHeight = newHeight ~= resizeState.Height
        and math.max(1, math.floor(newHeight / rectTransform.Scale.Y + 0.5)) or resizeState.NonScaledHeight
    rectTransform:Resize(Point(nonScaledWidth, nonScaledHeight), true)

    if sideTargets ~= nil then
        local offset = rectTransform.ScreenSpaceOffset
        rectTransform.ScreenSpaceOffset = Point(
            offset.X + newLeft - currentMenu.Rect.X,
            offset.Y + newTop - currentMenu.Rect.Y
        )
    elseif resizeState.Edge == "top" then
        rectTransform.ScreenSpaceOffset = Point(
            resizeState.ScreenOffsetX,
            resizeState.ScreenOffsetY + (newTop - resizeState.Top)
        )
    end

    menuX = currentMenu.Rect.X
    menuY = currentMenu.Rect.Y
    menuHeight = currentMenu.Rect.Height

    if list ~= nil then
        list:RecalculateChildren()
        list:UpdateScrollBarSize()
    end

    if newWidth ~= resizeState.Width or newHeight ~= resizeState.Height then
        Common.RestoreAutoScaledText(currentMenu)
    end

    return resizeState, menuX, menuY, menuHeight
end

-- Spectator buttons at the bottom take the row and height of the chat input, so they line up
-- with it at every resolution; the width follows the label.
function Common.FitBottomButton(button, horizontalPaddingPixels)
    if button == nil or button.TextBlock == nil then return end

    local input = Game.Client.ChatBox.InputBox.Rect
    local textWidth = button.TextBlock.TextSize.X * button.TextBlock.TextScale
    local width = math.max(1, math.ceil(textWidth + Common.SafeIntScale(horizontalPaddingPixels)))
    button.RectTransform:Resize(Point(width, input.Height), true)
    local _, screenHeight = Common.GetScreenSize()
    button.RectTransform.AbsoluteOffset = Point(button.RectTransform.AbsoluteOffset.X, screenHeight - input.Bottom)
end

function Common.IsAdminGhost()
    local character = Character.Controlled
    return character ~= nil and character.CharacterHealth.GetAffliction("vt_adminghost") ~= nil
end

-- spectators, and an admin ghost, which uses the spectator windows too
function Common.IsLocalCandidate()
    local character = Character.Controlled
    return character == nil or character.IsDead == true or Common.IsAdminGhost()
end

function Common.IsRoundStarted()
    return Game.RoundStarted == true
end

function Common.IsConnected()
    return Game.Client ~= nil
end

-- How far above the bottom edge the spectator windows' buttons go: on the chat input's row, or above an admin
-- ghost's hotbar. The hotbar is the lowest row of slots; the prosthetic slots sit higher, in the health window,
-- once it has been opened.
function Common.GetBottomButtonLift()
    local _, height = Common.GetScreenSize()
    if not Common.IsAdminGhost() then return height - Game.Client.ChatBox.InputBox.Rect.Bottom end
    local top = 0
    for position in Character.Controlled.Inventory.SlotPositions do
        if position.Y > top then top = position.Y end
    end
    return math.floor(height - top) + Common.GetGap()
end

function Common.ShouldShowBottomButton()
    return Common.IsConnected() and Common.IsRoundStarted() and Common.IsLocalCandidate()
end

function Common.UpdateSelectedItemMenu(state, identifier, onSelected)
    if state.Disabled then return nil end
    local character = Character.Controlled
    local item = character ~= nil and not character.IsDead and not character.IsIncapacitated and character.SelectedItem or nil
    if not Networking.IsActive or item == nil or item.Removed
        or (item.Prefab.Identifier ~= identifier and not item.HasTag(identifier)) or not character.CanInteractWith(item) then
        if state.SelectedItem ~= nil then state.CloseMenu() end
        state.SelectedItem = nil
        return nil
    end
    if state.SelectedItem ~= item then
        if state.SelectedItem ~= nil then state.CloseMenu() end
        state.SelectedItem = item
        onSelected(item)
    end
    return item
end

-- The windows of a round go above the HUD and the chat but under what the game keeps on top of everything: message
-- boxes, context menus and the pause menu, which it adds at order 0 after the screen and the client's HUD
-- (GUI.HandlePersistingElements in GUI.Update), and drop-down lists, which it adds at order 1. A window at an order
-- above 0 would cover them and take their clicks, so the windows are added at order 0 right after the client's HUD.
-- Each module gives a function that adds its open windows; they run in the order of their layer, so a window of a
-- higher layer is drawn over one of a lower layer, and ones of the same layer in the order they were given.
local windowLayers = {}

function Common.AddWindowLayer(layer, addWindows)
    local index = #windowLayers + 1
    while index > 1 and windowLayers[index - 1].Layer > layer do index = index - 1 end
    table.insert(windowLayers, index, { Layer = layer, Add = addWindows })
end

Hook.Patch("VoidTraitor.WindowLayers", "Barotrauma.Networking.GameClient", "AddToGUIUpdateList", function()
    if GUI.DisableHUD or GUI.Screen.Selected ~= Game.GameScreen then return end
    for _, entry in ipairs(windowLayers) do entry.Add() end
end, Hook.HookMethodType.After)

-- The module's buttons go with the HUD, its window into the window layers.
function Common.InstallHudPatch(patchIdentifier, stateKey, menuLayer)
    Hook.Patch(patchIdentifier, "Barotrauma.GameSession", "AddToGUIUpdateList", function()
        local state = rawget(_G, stateKey)
        if state == nil or state.Disabled or GUI.DisableHUD or state.ButtonRoot == nil then return end
        state.ButtonRoot:AddToGUIUpdateList(false, 0)
    end)
    Common.AddWindowLayer(menuLayer, function()
        local state = rawget(_G, stateKey)
        if state ~= nil and not state.Disabled and state.MenuRoot ~= nil then state.MenuRoot:AddToGUIUpdateList(false, 0) end
    end)
end

function Common.InstallPausePatch(patchIdentifier, stateKey)
    Hook.Patch(patchIdentifier, "Barotrauma.GUI", "TogglePauseMenu", {}, function(instance, p)
        local state = rawget(_G, stateKey)
        if state ~= nil and not state.Disabled and state.CurrentMenu ~= nil then
            if state.CloseMenu ~= nil then state.CloseMenu() end
            if p ~= nil then p.PreventExecution = true end
            return false
        end
    end, Hook.HookMethodType.Before)
end

return Common
