import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {test} from "node:test";
import ts from "typescript";

// All services below are in-memory fixtures. This suite never creates a client
// transport, opens system UI, or contacts the application backend.
const Fragment=Symbol("Fragment"),jsx=(type,props)=>({type,props}),runtime={jsx,jsxs:jsx,Fragment};
const walk=n=>!n||typeof n!=="object"?[]:Array.isArray(n)?n.flatMap(walk):[n,...walk(n.props?.children)];
const find=(tree,id)=>walk(tree).find(n=>n.props?.testID===id);
const flatten=s=>Array.isArray(s)?Object.assign({},...s.filter(Boolean).map(flatten)):s??{};
const tick=()=>new Promise(resolve=>setImmediate(resolve));
const children={forEach:(value,fn)=>[value].flat(Infinity).forEach((child,index)=>{if(child!==null&&child!==undefined&&typeof child!=="boolean")fn(child,index);}),toArray:value=>[value].flat(Infinity).filter(v=>v!==null&&v!==undefined&&typeof v!=="boolean")};
function load(path,deps={}){const module={exports:{}};new Function("require","module","exports",ts.transpileModule(readFileSync(path,"utf8"),{compilerOptions:{target:ts.ScriptTarget.ES2022,module:ts.ModuleKind.CommonJS,jsx:ts.JsxEmit.ReactJSX}}).outputText)(name=>{if(name==="@/src/liveCommunityGate")return load("src/liveCommunityGate.ts");if(name==="./ButtonMaterial"||name==="@/src/uiuxfinal/ButtonMaterial")return {FrostedPressable:deps["react-native"]?.Pressable??"Pressable",ButtonBackdrop:"ButtonBackdrop"};if(name==="@/src/keyboard/AppKeyboard")return {NuriTextInput:deps["react-native"]?.TextInput??"Input",useAppKeyboardVisible:()=>false,useAppKeyboard:()=>({visible:false,height:0,activeHostId:null,dismiss:()=>{}}),AppKeyboardScope:({children})=>children,AppKeyboardHost:"AppKeyboardHost"};if(name.startsWith("@/assets/"))return name;if (name === "@/src/personalAvatar") return { personalAvatarAvailable: () => false, readPersonalAvatar: async () => null }; if (name === "@/src/profileDisplayName") return load("src/profileDisplayName.ts"); if (name === "expo-image-picker" || name === "@/src/chatImageInput") return {}; assert.ok(name in deps,"Unexpected dependency "+name);return deps[name];},module,module.exports);return module.exports;}
function runner(){const slots=[],effects=[];let cursor=0,pending=[];const same=(a,b)=>a&&b&&a.length===b.length&&a.every((v,i)=>v===b[i]);const react={Children:children,Fragment,cloneElement:(element,props)=>({...element,key:props.key,props:{...element.props,...props}}),isValidElement:n=>Boolean(n&&typeof n==="object"&&"type"in n),useState(initial){const i=cursor++;if(!slots[i])slots[i]={value:typeof initial==="function"?initial():initial};slots[i].set??=next=>{slots[i].value=typeof next==="function"?next(slots[i].value):next;};return[slots[i].value,slots[i].set];},useRef(initial){return slots[cursor++]??={current:initial};},useCallback(fn,deps){const i=cursor++;if(!slots[i]||!same(slots[i].deps,deps))slots[i]={fn,deps};return slots[i].fn;},useEffect(fn,deps){const i=cursor++;if(!effects[i]||!same(effects[i].deps,deps))pending.push(()=>{effects[i]?.cleanup?.();effects[i]={deps,cleanup:fn()};});},useSyncExternalStore(_subscribe,snapshot){cursor++;return snapshot();}};return{react,render(fn){cursor=0;pending=[];const tree=fn();pending.forEach(fn=>fn());return tree;},unmount(){effects.forEach(e=>e?.cleanup?.());}};}
function controls({locale="zh-CN",bottom=34,os="ios"}={}){const r=runner(),listeners=new Map();const native={View:"View",ScrollView:"Scroll",Pressable:"Pressable",TextInput:"Input",ActivityIndicator:"Loading",Platform:{OS:os},Keyboard:{metrics:()=>null,addListener:(name,fn)=>{listeners.set(name,fn);return{remove:()=>listeners.delete(name)};}}};const C=load("src/uiuxfinal/Settings.tsx",{react:r.react,"react/jsx-runtime":runtime,"react-native":native,"expo-image":{Image:"Image"},"react-native-safe-area-context":{useSafeAreaInsets:()=>({bottom})},"@/src/i18n":{useT:()=>({locale})},"@/src/uiux48/Primitives":{NuriIcon:"Icon"},"@/src/uiux48/inputLayout":load("src/uiux48/inputLayout.ts"),"./Primitives":{FinalText:"Text",FINAL_COLOR:{ink:"#4A454D",accent:"#735C84",coral:"#EB8183",selected:"#C1A0DD"}}});return{...r,C,listeners};}

test("Settings controls keep the original field, caption, row and chevron geometry",()=>{
 for(const locale of ["zh-CN","zh-TW","en"]){const f=controls({locale}),field=f.render(()=>f.C.SettingsField({label:"Name",value:"Original draft"})),input=walk(field).find(n=>n.type==="Input"),style=flatten(input.props.style);assert.equal(style.height,54);assert.equal(style.lineHeight,24);assert.equal(style.fontWeight,"400");assert.equal(style.backgroundColor,"rgba(255,250,245,.9)");assert.equal(style.borderColor,"rgba(93,80,96,.12)");assert.equal(style.textAlignVertical,"center");assert.equal(style.paddingVertical,0);assert.equal(style.fontFamily,locale==="zh-CN"?"NotoSansSC_400Regular":undefined);
 const row=f.C.SettingsRow({label:"Baby",detail:"Profile",onPress(){}});assert.equal(row.props.style.paddingVertical,14);const icon=walk(row).find(n=>n.type==="Icon");assert.equal(icon.props.size,20);assert.equal(icon.props.color,"#5C5662");f.unmount();}
});
test("two-column choice groups preserve an empty half-slot instead of widening their last choice",()=>{
 const f=controls();for(const count of [2,3,4]){const items=Array.from({length:count},(_,i)=>jsx("Choice",{label:String(i)})),tree=f.C.SettingsChoices({children:items}),rows=tree.props.children;assert.equal(rows.length,Math.ceil(count/2));assert.ok(rows.every(row=>row.props.style.gap===10));if(count===3){const empty=walk(rows.at(-1)).find(n=>n.type==="View"&&n.props?.style?.flex===1);assert.ok(empty);assert.equal(empty.props.style.minWidth,0);assert.equal(empty.props.style.paddingHorizontal,10,"The empty sibling must have the same flex padding basis, or the last choice grows 10pt wider");}}
 const choice=f.C.SettingsChoice({label:"Caregiver",selected:false,onPress(){}});assert.equal(choice.props.style.flex,1);assert.equal(choice.props.style.minHeight,44);assert.equal(choice.props.style.borderRadius,22);assert.equal(choice.props.style.boxShadow,"0px 4px 4px rgba(0,0,0,.25)");f.unmount();
});
test("a form footer is extracted from fragments without changing its callback or normal page children",()=>{
 const f=controls(),calls=[],save=jsx("Save",{onPress:()=>calls.push("save")}),parts=f.C.settingsPageParts([jsx(Fragment,{children:["body",false,jsx(f.C.SettingsFormFooter,{children:save})]})]);assert.deepEqual(parts.body,["body"]);assert.equal(parts.footer.length,1);assert.equal(parts.footer[0].props.onPress,save.props.onPress);assert.deepEqual(calls,[]);parts.footer[0].props.onPress();assert.deepEqual(calls,["save"]);f.unmount();
});
test("fixed footer owns one safe inset, responds to docked keyboards, and clears listeners",()=>{
 for(const os of ["ios","android"]){const f=controls({os}),props={children:["body",jsx(f.C.SettingsFormFooter,{children:"save"})]};let tree=f.render(()=>f.C.SettingsPage(props));assert.equal(find(tree,"settings-form-footer").props.style.paddingBottom,66);assert.equal(tree.props.style.paddingBottom,0);tree.props.ref.current={measureInWindow:fn=>fn(0,122,402,752)};tree.props.onLayout();f.listeners.get("keyboardWillShow")({endCoordinates:{screenY:540,height:334,width:402}});tree=f.render(()=>f.C.SettingsPage(props));assert.equal(tree.props.style.paddingBottom,334);assert.equal(find(tree,"settings-form-footer").props.style.paddingBottom,12);
 // An already resized Android/native viewport must not consume this twice.
 tree.props.ref.current={measureInWindow:fn=>fn(0,122,402,418)};tree.props.onLayout();tree=f.render(()=>f.C.SettingsPage(props));assert.equal(tree.props.style.paddingBottom,0);assert.equal(find(tree,"settings-form-footer").props.style.paddingBottom,12);
 f.listeners.get("keyboardDidHide")();tree=f.render(()=>f.C.SettingsPage(props));assert.equal(tree.props.style.paddingBottom,0);assert.equal(find(tree,"settings-form-footer").props.style.paddingBottom,66);f.unmount();assert.equal(f.listeners.size,0);}
});
test("floating keyboards and pages without form actions never add a false bottom inset",()=>{
 const f=controls(),props={children:["body",jsx(f.C.SettingsFormFooter,{children:"save"})]};let tree=f.render(()=>f.C.SettingsPage(props));tree.props.ref.current={measureInWindow:fn=>fn(0,122,402,752)};tree.props.onLayout();f.listeners.get("keyboardWillShow")({endCoordinates:{screenY:540,height:200,width:250}});tree=f.render(()=>f.C.SettingsPage(props));assert.equal(tree.props.style.paddingBottom,0);assert.equal(find(tree,"settings-form-footer").props.style.paddingBottom,66);f.unmount();const plain=controls();tree=plain.render(()=>plain.C.SettingsPage({children:"menu"}));assert.equal(tree.type,"Scroll");assert.equal(plain.listeners.size,0);plain.unmount();
});
test("compact multiline fields retain composition callbacks, top alignment, growth and scrolling",()=>{
 const f=controls(),events=[],props={value:"中文草稿\nSecond line",multiline:true,compactMultiline:true,onChangeText:v=>events.push(v),onContentSizeChange:e=>events.push(e.nativeEvent.contentSize.height)};let tree=f.render(()=>f.C.SettingsField(props)),input=walk(tree).find(n=>n.type==="Input");assert.equal(flatten(input.props.style).height,54);assert.equal(flatten(input.props.style).textAlignVertical,"top");input.props.onChangeText("中文拼音 composition");input.props.onContentSizeChange({nativeEvent:{contentSize:{height:96.25}}});tree=f.render(()=>f.C.SettingsField(props));input=walk(tree).find(n=>n.type==="Input");assert.equal(flatten(input.props.style).height,97);assert.deepEqual(events,["中文拼音 composition",96.25]);assert.equal(input.props.multiline,true);assert.notEqual(input.props.scrollEnabled,false);f.unmount();
});
test("original switch artwork has a full row switch target and never changes state during render",()=>{
 for(const value of [false,true])for(const disabled of [false,true]){const f=controls(),calls=[],tree=f.C.SettingsToggle({label:"History",detail:"Preferences",value,disabled,onChange:v=>calls.push(v)}),image=walk(tree).find(n=>n.type==="Image");assert.equal(tree.props.accessibilityRole,"switch");assert.deepEqual(tree.props.accessibilityState,{checked:value,disabled});assert.equal(tree.props.style.minHeight,68);assert.equal(image.props.style.width,value?32.5:44);assert.equal(image.props.style.height,value?20:44);assert.ok(image.props.source.endsWith(value?"settings-switch-on.svg":"settings-switch-off.svg"));const artbox=walk(tree).find(n=>n.props?.style?.marginLeft===-5.75);assert.equal(artbox.props.style.width,44);assert.equal(artbox.props.style.height,44);assert.deepEqual(calls,[]);tree.props.onPress();assert.deepEqual(calls,disabled?[]:[!value]);f.unmount();}
});
test("switch source roots remain original dimensions rather than compressing the 44pt off artwork",()=>{
 for(const [name,width,height] of [["on",32.5,20],["off",44,44]]){const svg=readFileSync(`assets/final-flow-20261101/settings-switch-${name}.svg`,"utf8"),root=svg.match(/<svg\b[^>]*>/)?.[0];assert.ok(root);assert.match(root,new RegExp(`width="${width}"`));assert.match(root,new RegExp(`height="${height}"`));}
});
test("account actions stay textual with bounded 44pt targets and accurate danger colors",()=>{
 const f=controls();for(const danger of [false,true]){const tree=f.C.SettingsAction({label:"Action",danger,onPress(){}});assert.equal(tree.props.style.minHeight,44);assert.equal(tree.props.style.marginVertical,-10);assert.equal(tree.props.children.props.style.color,danger?"#9A606A":"#735C84");assert.equal(walk(tree).some(n=>n.type==="Icon"),false);}f.unmount();
});

function screen(path,params={},options={}){
 const r=runner(),calls=[],routes=[];let owner=1,consent=options.consent??"allowed",privacy={language:"en",allow_history_training:true,allow_external_content_research:false,daily_push:true},preferences={enabled:true,reminders_enabled:true,chat_enabled:true,care_enabled:true,quiet_hours_start:"22:00",quiet_hours_end:"08:00",time_zone:"UTC",max_per_day:4,show_preview:false};
 const auth={getIdentityGeneration:()=>owner,getSessionGeneration:()=>owner,subscribeSessionBoundary:()=>()=>{},getToken:async()=>`fixture-${owner}`};
 const api={listChildren:async()=>[{id:"child-fixture",nickname:"Original child",birth_date:options.birthDate??"2010-01-01",gender:"other",notes:"Existing notes\n第二行",allergies:["egg"]}],getPrivacy:async()=>({...privacy}),listFavorites:async()=>[],listCollections:async()=>[],me:async()=>({nickname:"Original parent",city:"Toronto",parent_role:"mom",email:"fixture@example.invalid",avatar_url:"https://image.example.invalid/current.jpg",top_concerns:["sleep"],help_preference:"both",hobbies:"Original multiline\n原文"}),updateMe:async body=>{calls.push(["updateMe",body]);if(options.failSave)throw Error("fixture save failure");return body;},setPrivacy:async body=>{calls.push(["setPrivacy",body]);if(options.failSave)throw Error("fixture save failure");privacy={...body};return privacy;},updateChild:async(id,body)=>{calls.push(["updateChild",id,body]);return body;},addChild:async body=>{calls.push(["addChild",body]);return body;},deleteChild:async id=>{calls.push(["deleteChild",id]);},wipe:async()=>{calls.push(["wipe"]);return{ok:true};},getNotificationPreferences:async()=>({...preferences}),setNotificationPreferences:async body=>{calls.push(["setNotificationPreferences",body]);preferences={...body};return preferences;}};
 const scope=load("src/useAccountState.ts",{react:r.react,"./api":{auth}}),settings=Object.fromEntries(["SettingsPage","SettingsRow","SettingsToggle","SettingsButton","SettingsField","SettingsChoice","SettingsChoices","SettingsFormFooter","SettingsDivider","SettingsAction"].map(n=>[n,n]));
 const native={View:"View",Text:"Text",Pressable:"Pressable",ScrollView:"Scroll",TextInput:"Input",Switch:"Switch",Platform:{OS:options.os??"ios"},Linking:{openURL:async()=>{}},AppState:{addEventListener:()=>({remove(){}})},StyleSheet:{create:x=>x},useWindowDimensions:()=>({width:options.width??402})};
 const deps={react:r.react,"react/jsx-runtime":runtime,"react-native":native,"expo-router":{useLocalSearchParams:()=>params,useRouter:()=>({push:p=>routes.push(p),replace:p=>routes.push(p),dismissTo:p=>routes.push(p),canGoBack:()=>false,setParams:p=>Object.assign(params,p)}),useFocusEffect:fn=>r.react.useEffect(fn,[fn])},"@/src/api":{api,auth,apiErrorDetail: () => "",isAuthError:()=>false},"@/src/useAccountState":scope,"@/src/useAIConsent":{useAIConsent:()=>({state:{status:consent}})},"@/src/components/NativeSafeAreaView":{SafeAreaView:"Safe"},"@expo/vector-icons":{Ionicons:"Icon"},"@/src/child-age":load("src/child-age.ts"),"@/src/components/ConfirmDialog":{default:"ConfirmDialog",__esModule:true},"@/src/i18n":{useT:()=>({locale:"en",t:s=>s,chooseLanguage:async v=>v,languageMode:"system",setLocale:async()=>{}}),translate:(_locale,s)=>s,LOCALES:["zh-CN","zh-TW","en"],LOCALE_LABELS:{"zh-CN":"简体中文","zh-TW":"繁體中文",en:"English"}},"@/src/nativeShell":{usePurchaseAllowed:()=>false},"@/src/nativePush":{getReminderSettings:async()=>({permissionStatus:"authorized"}),openNotificationSettings:async()=>{},requestNotificationPermission:async()=>{}},"@/src/theme":{},"@/src/uiux48/Primitives":Object.fromEntries(["CardStack","CenteredCard","GlassSurface","NuriText","InlineState","IconAction"].map(n=>[n,n])),"@/src/uiuxfinal/Settings":settings,"@/src/uiuxfinal/Primitives":{FinalText:"FinalText"},"@/src/uiuxfinal/UserAvatar":{UserAvatar:"UserAvatar"},"@/src/uiux48/Scene":{NuriAvatar:"Avatar"},"@/src/uiux48/Theme":{useNuriTheme:()=>({ink:"#4A454D"})},"@/src/uiux48/StateCard":{StateCard:"StateCard"},"@/src/collectionActions":load("src/collectionActions.ts"),"@/src/authExpiredRecovery":{useExpiredSessionRecovery:()=>({blocked:false,recover:async()=>{}})},"@/src/uiuxfinal/ChildDateDialog":{ChildDateDialog:"DateDialog"}};
 Object.assign(deps,{
  "@/src/release/currentNativeRelease":{isCurrentNativeRelease:()=>false},
  "@/src/appleSignIn":{canUseNativeAppleSignIn:()=>false},
  "@/src/components/AppleSignInButton":{default:"AppleSignInButton",__esModule:true},
  "@/src/components/LocalActivityAreaSettings":{default:"LocalActivityAreaSettings",__esModule:true},
  "@/src/components/MemoriesSection":{default:"MemoriesSection",__esModule:true},
  "@/src/components/NearbyEventsSettings":{NearbyEventsSettings:"NearbyEventsSettings"},
  "@/src/components/NearbyLocationSetting":{NearbyLocationSetting:"NearbyLocationSetting"},
  "@/src/nearbyEvents":{nearbyEventsAvailable:()=>options.nativeNearby??false,nearbyNotificationSettingsChanged:async()=>{}},
  "@/src/localActivities":load("src/localActivities.ts",{"./externalContent":load("src/externalContent.ts")}),
 });
 if(options.pushBridge)deps["@/src/nativePush"]=options.pushBridge;
 const Component=load(path,deps).default;let tree;return{calls,routes,render:()=>tree=r.render(Component),find:id=>find(tree,id),kind:type=>walk(tree).find(n=>n.type===type),changeAccount:()=>owner++,setConsent:value=>consent=value,unmount:r.unmount,settle:async()=>{for(let i=0;i<5;i++){await tick();tree=r.render(Component);}return tree;}};
}
test("web settings open family memory and expose profile correction without deleting chat", async()=>{
 const main=screen("app/(tabs)/profile.tsx",{}, {os:"web"});
 const page=screen("app/(tabs)/profile.tsx",{section:"memories"},{os:"web"});
 try{
   main.render();await main.settle();
   main.find("profile-section-memories").props.onPress();
   assert.equal(main.routes.at(-1).params.section,"memories");
   page.render();await page.settle();
   const actions=page.kind("MemoriesSection").props;
   actions.onEdit(null);assert.equal(page.routes.at(-1).params.section,"personal");
   actions.onEdit("child-fixture");assert.equal(page.routes.at(-1).params.id,"child-fixture");
   actions.onAdd();assert.equal(page.routes.at(-1),"/child/new");
   actions.onPreferences();assert.equal(page.routes.at(-1).params.section,"preferences");
 }finally{main.unmount();page.unmount();}
});
test("family records are editable at source, unlike forgettable messages", async()=>{
 const r=runner(),capture=()=>1,current=ticket=>ticket===1;
 const rows=[
   {id:"profile:parent",child_id:null,text:"Parent",source:"onboarding",deletable:false},
   {id:"m1",text:"A saved chat note",standing:false},
 ];
 const Component=load("src/components/MemoriesSection.tsx",{
   react:r.react,"react/jsx-runtime":runtime,"react-native":{View:"View",Pressable:"Pressable"},
   "@/src/api":{api:{listMemories:async()=>rows}},
   "@/src/useAccountState":{useAccountScope:()=>({capture,current}),useAccountState:r.react.useState},
   "@/src/i18n":{useT:()=>({locale:"en"})},"@/src/uiux48/Theme":{useNuriTheme:()=>({})},
   "@/src/uiux48/Primitives":{InlineState:"InlineState",NuriText:"Text"},
   "@/src/components/ConfirmDialog":{default:"ConfirmDialog",__esModule:true},
 }).default;
 const render=()=>r.render(()=>Component({}));
 try {
   render();await tick();const tree=render();
   assert.ok(find(tree,"memory-edit-profile:parent"));
   assert.equal(find(tree,"memory-forget-profile:parent"),undefined);
   assert.ok(find(tree,"memory-forget-m1"));
   assert.ok(find(tree,"memory-add-child"));
 }finally{r.unmount();}
});
test("Alpha settings manage the activity area once while legacy and other flavors use their own boundaries", async()=>{
 const originalFlavor=process.env.EXPO_PUBLIC_RELEASE_FLAVOR,originalFlag=process.env.EXPO_PUBLIC_LOCAL_ACTIVITIES_TEST;
 const screens=[];
 const open=(path,params={})=>{const view=screen(path,params,{nativeNearby:true});screens.push(view);view.render();return view;};
 try{
  process.env.EXPO_PUBLIC_RELEASE_FLAVOR="live-alpha";
  process.env.EXPO_PUBLIC_LOCAL_ACTIVITIES_TEST="1";
  const destination={pathname:"/(tabs)/profile",params:{section:"nearby"}};
  const profile=open("app/(tabs)/profile.tsx");
  assert.ok(profile.kind("NearbyLocationSetting"));
  profile.find("profile-section-nearby").props.onPress();
  assert.deepEqual(profile.routes,[destination]);
  const area=open("app/(tabs)/profile.tsx",destination.params);
  assert.ok(area.kind("LocalActivityAreaSettings"));
  assert.equal(area.kind("NearbyEventsSettings"),undefined);
  const notifications=open("app/notification-settings.tsx");
  notifications.find("notification-local-activities-settings").props.onPress();
  assert.deepEqual(notifications.routes,[destination]);
  process.env.EXPO_PUBLIC_LOCAL_ACTIVITIES_TEST="0";
  const legacy=open("app/(tabs)/profile.tsx",destination.params);
  assert.ok(legacy.kind("NearbyEventsSettings"));
  assert.equal(legacy.kind("LocalActivityAreaSettings"),undefined);
  process.env.EXPO_PUBLIC_LOCAL_ACTIVITIES_TEST="1";
  for(const flavor of ["early-access","app-store"]){
   process.env.EXPO_PUBLIC_RELEASE_FLAVOR=flavor;
   const unrelatedProfile=open("app/(tabs)/profile.tsx");
   assert.equal(unrelatedProfile.find("profile-section-nearby"),undefined);
   assert.equal(unrelatedProfile.kind("NearbyLocationSetting"),undefined);
   assert.equal(open("app/notification-settings.tsx").find("notification-local-activities-settings"),undefined);
  }
 }finally{
  screens.forEach(view=>view.unmount());
  if(originalFlavor===undefined)delete process.env.EXPO_PUBLIC_RELEASE_FLAVOR;
  else process.env.EXPO_PUBLIC_RELEASE_FLAVOR=originalFlavor;
  if(originalFlag===undefined)delete process.env.EXPO_PUBLIC_LOCAL_ACTIVITIES_TEST;
  else process.env.EXPO_PUBLIC_LOCAL_ACTIVITIES_TEST=originalFlag;
 }
});
test("browser notification preferences remain real while UIKit permissions and settings are never invoked",async()=>{
 const nativeCalls=[],pushBridge=Object.fromEntries(["getReminderSettings","openNotificationSettings","requestNotificationPermission"].map(name=>[name,async()=>{nativeCalls.push(name);throw Error("UIKit is unavailable in the browser");}]));
 for(const width of [320,402,1024]){const p=screen("app/notification-settings.tsx",{}, {os:"web",width,pushBridge});try{p.render();await p.settle();assert.deepEqual(nativeCalls,[]);assert.match(p.find("notification-system-status").props.children,/Device push is not registered/);p.find("notification-system-settings").props.onPress();p.render();assert.match(p.find("notification-settings-result").props.children,/Browser device-push registration is not available/);p.find("notification-advanced").props.onPress();p.render();p.find("notification-history-entry").props.onPress();assert.deepEqual(p.routes,["/notifications"]);p.find("notification-chat").props.onChange(false);p.render();p.find("notification-settings-save").props.onPress();await p.settle();assert.deepEqual(p.calls.map(c=>c[0]),["setNotificationPreferences"]);assert.equal(p.calls[0][1].chat_enabled,false);assert.ok(p.find("notification-settings-saved"));assert.deepEqual(nativeCalls,[]);}finally{p.unmount();}}
 const permission=screen("app/notification-settings.tsx",{uiState:"permission"},{os:"web",pushBridge});try{permission.render();await permission.settle();permission.find("notification-permission-allow").props.onPress();await permission.settle();assert.match(permission.find("notification-permission-result").props.children,/Browser device-push registration is not available/);assert.deepEqual(nativeCalls,[]);assert.deepEqual(permission.calls,[]);permission.find("notification-permission-skip").props.onPress();assert.deepEqual(permission.routes,["/notification-settings"]);}finally{permission.unmount();}
});
for(const consent of ["allowed","not_allowed"])test(`privacy AI status ${consent} opens explicit consent without granting, withdrawing or writing`,async()=>{
 const p=screen("app/(tabs)/profile.tsx",{section:"privacy"},{consent});try{p.render();await p.settle();const toggle=p.find("profile-ai-permission");assert.equal(toggle.props.value,consent==="allowed");toggle.props.onChange(consent!=="allowed");assert.deepEqual(p.routes,["/ai-permission"]);assert.deepEqual(p.calls,[]);}finally{p.unmount();}
});
test("privacy preference failure rolls the visible draft back and never claims a save",async()=>{
 const p=screen("app/(tabs)/profile.tsx",{section:"privacy"},{failSave:true});try{p.render();await p.settle();p.find("privacy-toggle-history").props.onChange(false);p.render();p.find("privacy-save").props.onPress();await p.settle();assert.equal(p.find("privacy-toggle-history").props.value,true);assert.equal(p.find("privacy-toggle-external-research").props.value,false);assert.ok(p.find("profile-action-result"));assert.equal(p.find("profile-saved-card"),undefined);}finally{p.unmount();}
});
test("account clear-data and sign-out presentation preserve the explicit broad deletion confirmation",async()=>{
 const p=screen("app/(tabs)/profile.tsx",{section:"account"});try{p.render();await p.settle();assert.equal(p.find("profile-delete-account").type,"SettingsAction");assert.equal(p.find("profile-logout-btn").type,"SettingsAction");const dialog=p.kind("ConfirmDialog");assert.match(dialog.props.message,/child profiles, conversations, tasks and reflections/);assert.deepEqual(p.calls,[]);dialog.props.onConfirm();await p.settle();assert.deepEqual(p.calls,[["wipe"]]);assert.ok(p.find("profile-cleared-card"));}finally{p.unmount();}
});
test("personal form passes through the real avatar and preserves updateMe data instead of uploading",async()=>{
 const p=screen("app/(tabs)/profile.tsx",{section:"personal"});try{p.render();await p.settle();assert.equal(p.kind("UserAvatar").props.photoURL,"https://image.example.invalid/current.jpg");p.find("profile-name").props.onChangeText("原文 New name");p.render();p.kind("SettingsButton").props.onPress();await p.settle();assert.deepEqual(p.calls,[["updateMe",{nickname:"原文 New name",city:"Toronto",parent_role:"mom"}]]);assert.ok(p.find("profile-saved-card"));}finally{p.unmount();}
});
test("child primary fields retain historical birthdays, multiline notes and original update payload",async()=>{
 const p=screen("app/child/[id].tsx",{id:"child-fixture",uiState:"edit"});try{p.render();await p.settle();assert.equal(p.find("child-birth-date").props.value,"2010-01-01");assert.equal(p.find("child-notes").props.multiline,true);assert.equal(p.find("child-notes").props.value,"Existing notes\n第二行");assert.equal(p.find("child-born"),undefined);p.find("child-more").props.onPress();p.render();assert.ok(p.find("child-born"));assert.ok(p.find("child-expecting"));p.find("child-save-btn").props.onPress();await p.settle();assert.deepEqual(p.calls,[["updateChild","child-fixture",{nickname:"Original child",birth_date:"2010-01-01",gender:"other",allergies:["egg"],notes:"Existing notes\n第二行"}]]);}finally{p.unmount();}
});
test("child due-date mode remains explicitly reachable, validates, and saves the selected date",async()=>{
 const p=screen("app/child/[id].tsx",{id:"child-fixture",uiState:"edit"});try{p.render();await p.settle();p.find("child-more").props.onPress();p.render();p.find("child-expecting").props.onPress();p.render();assert.equal(p.find("child-birth-date").props.value,"");assert.equal(p.find("child-save-btn").props.disabled,true);const due=new Date(Date.now()+90*86400000).toISOString().slice(0,10);p.find("child-birth-date").props.onChangeText(due);p.render();assert.equal(p.find("child-save-btn").props.disabled,false);p.find("child-save-btn").props.onPress();await p.settle();assert.equal(p.calls[0][2].birth_date,due);}finally{p.unmount();}
});
test("notification form keeps real preference contracts and history/reload reachable through More",async()=>{
 const p=screen("app/notification-settings.tsx");try{p.render();await p.settle();assert.equal(p.find("notification-chat").props.label,"Chat notifications");assert.equal(p.find("notification-chat").props.value,true);assert.deepEqual(p.calls,[]);p.find("notification-advanced").props.onPress();p.render();assert.ok(p.find("notification-history-entry"));assert.ok(p.find("notification-settings-retry"));p.find("notification-chat").props.onChange(false);p.render();p.find("notification-settings-save").props.onPress();await p.settle();assert.equal(p.calls.length,1);assert.equal(p.calls[0][0],"setNotificationPreferences");assert.equal(p.calls[0][1].chat_enabled,false);assert.equal(p.calls[0][1].quiet_hours_start,"22:00");const saved=p.find("notification-settings-saved");assert.equal(saved.props.title,"Settings saved");assert.equal(saved.props.message,"Your notification preferences have been saved.");assert.equal(saved.props.note,undefined);assert.equal(saved.props.primary.label,"Done");saved.props.primary.onPress();p.render();assert.ok(p.find("notification-settings-save"));assert.equal(p.calls.length,1,"Dismissing save feedback must not send another request");}finally{p.unmount();}
});
