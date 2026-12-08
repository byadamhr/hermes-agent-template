/**
 * Hermes Try-On — Dashboard Plugin v3
 * Try-on with crop, views, context, gallery, and video.
 * Plain IIFE. Uses window.__HERMES_PLUGIN_SDK__.
 */
(function () {
  "use strict";
  var SDK = window.__HERMES_PLUGIN_SDK__;
  if (!SDK) return;
  var React = SDK.React;
  var h = React.createElement;
  var useState = SDK.hooks.useState;
  var useCallback = SDK.hooks.useCallback;
  var useRef = SDK.hooks.useRef;
  var useEffect = SDK.hooks.useEffect;
  var API = "/api/plugins/tryon";
  var _VERSION = "v3.1"; // cache bust

  function authHeaders() {
    var t = window.__HERMES_SESSION_TOKEN__ || "";
    return { "X-Hermes-Session-Token": t };
  }

  function fetchBlobUrl(url) {
    return fetch(url, { headers: authHeaders() })
      .then(function (r) { if (!r.ok) throw new Error("Fetch failed"); return r.blob(); })
      .then(function (b) { return URL.createObjectURL(b); });
  }

  /* ---------- CropTool ---------- */
  function CropTool(props) {
    var imageSrc = props.imageSrc, onCrop = props.onCrop;
    var cRef = useRef(null), imgRef = useRef(null);
    var _d = useState(false); var dragging = _d[0], setDragging = _d[1];
    var _s = useState(null); var start = _s[0], setStart = _s[1];
    var _c = useState({x:0,y:0,w:0,h:0}); var crop = _c[0], setCrop = _c[1];
    var _is = useState({w:0,h:0}); var imgSize = _is[0], setImgSize = _is[1];

    useEffect(function(){
      var img=new Image();
      img.onload=function(){
        imgRef.current=img;
        // On mobile, use more of the screen width
        var isMobile=window.innerWidth<600;
        var maxW=isMobile?window.innerWidth-40:500;
        var maxH=isMobile?300:400;
        var s=Math.min(maxW/img.width,maxH/img.height,1);
        var w=Math.round(img.width*s),hh=Math.round(img.height*s);
        setImgSize({w:w,h:hh,scale:s});
        setCrop({x:0,y:0,w:w,h:hh});
      };
      img.src=imageSrc;
    },[imageSrc]);

    var pos=function(e){var r=cRef.current.getBoundingClientRect();var cx=e.touches?e.touches[0].clientX:e.clientX;var cy=e.touches?e.touches[0].clientY:e.clientY;return{x:Math.max(0,Math.min(cx-r.left,imgSize.w)),y:Math.max(0,Math.min(cy-r.top,imgSize.h))};};
    var onDown=function(e){e.preventDefault();var p=pos(e);setStart(p);setDragging(true);setCrop({x:p.x,y:p.y,w:0,h:0});};
    var onMove=function(e){if(!dragging||!start)return;e.preventDefault();var p=pos(e);setCrop({x:Math.min(start.x,p.x),y:Math.min(start.y,p.y),w:Math.abs(p.x-start.x),h:Math.abs(p.y-start.y)});};
    var onUp=function(){setDragging(false);setStart(null);};
    var apply=function(){if(!imgRef.current||crop.w<10){onCrop(null);return;}var c=document.createElement("canvas");var s=imgSize.scale;c.width=Math.round(crop.w/s);c.height=Math.round(crop.h/s);c.getContext("2d").drawImage(imgRef.current,Math.round(crop.x/s),Math.round(crop.y/s),c.width,c.height,0,0,c.width,c.height);c.toBlob(function(b){onCrop(new File([b],"garment_cropped.jpg",{type:"image/jpeg"}));},"image/jpeg",0.92);};

    if(!imgSize.w)return null;
    return h("div",{className:"tryon-crop-overlay"},
      h("div",{className:"tryon-crop-header"},h("span",{className:"tryon-crop-title"},"Crop to item"),h("span",{className:"tryon-crop-hint"},"Drag to select the garment area")),
      h("div",{ref:cRef,className:"tryon-crop-container",style:{width:imgSize.w,height:imgSize.h,position:"relative"},onMouseDown:onDown,onMouseMove:onMove,onMouseUp:onUp,onTouchStart:onDown,onTouchMove:onMove,onTouchEnd:onUp},
        h("img",{src:imageSrc,className:"tryon-crop-img",style:{width:imgSize.w,height:imgSize.h},draggable:false}),
        h("div",{className:"tryon-crop-box",style:{left:crop.x,top:crop.y,width:crop.w,height:crop.h}}),
        crop.w>0&&h("div",{className:"tryon-crop-dim",style:{left:0,top:0,width:imgSize.w,height:crop.y}}),
        crop.w>0&&h("div",{className:"tryon-crop-dim",style:{left:0,top:crop.y+crop.h,width:imgSize.w,height:imgSize.h-crop.y-crop.h}}),
        crop.w>0&&h("div",{className:"tryon-crop-dim",style:{left:0,top:crop.y,width:crop.x,height:crop.h}}),
        crop.w>0&&h("div",{className:"tryon-crop-dim",style:{left:crop.x+crop.w,top:crop.y,width:imgSize.w-crop.x-crop.w,height:crop.h}})),
      h("div",{className:"tryon-crop-actions"},
        h("button",{className:"tryon-btn-change",onClick:function(){onCrop(null);}},"Skip crop"),
        h("button",{className:"tryon-btn-run",onClick:apply},"Apply crop")));
  }

  /* ---------- Gallery ---------- */
  function Gallery(props) {
    var onSelect = props.onSelect;
    var _f=useState([]);var files=_f[0],setFiles=_f[1];
    var _l=useState(true);var loading=_l[0],setLoading=_l[1];
    var _ex=useState(false);var expanded=_ex[0],setExpanded=_ex[1];
    var _blobs=useState({});var blobs=_blobs[0],setBlobs=_blobs[1];
    var _playing=useState(null);var playing=_playing[0],setPlaying=_playing[1];

    var load=useCallback(function(){
      setLoading(true);
      fetch(API+"/gallery",{headers:authHeaders()})
        .then(function(r){return r.json();})
        .then(function(d){
          var fl=d.files||[];
          setFiles(fl);
          fl.forEach(function(f){
            // Load both images and videos as blob URLs
            if(f.is_image||f.is_video){
              fetchBlobUrl(f.url).then(function(blobUrl){
                setBlobs(function(prev){var n={};for(var k in prev)n[k]=prev[k];n[f.name]=blobUrl;return n;});
              }).catch(function(){});
            }
          });
        })
        .catch(function(){setFiles([]);})
        .finally(function(){setLoading(false);});
    },[]);
    useEffect(function(){load();},[load]);
    if(loading)return h("div",{className:"tryon-gallery-loading"},"Loading gallery...");
    if(files.length===0)return null;
    var shown=expanded?files:files.slice(0,8);
    return h("div",{className:"tryon-gallery"},
      h("div",{className:"tryon-gallery-header"},h("span",{className:"tryon-gallery-title"},"Recent generations"),h("span",{className:"tryon-gallery-count"},files.length+" files")),
      h("div",{className:"tryon-gallery-grid"},shown.map(function(f){
        var blobUrl=blobs[f.name];
        var isPlaying=playing===f.name;
        if(f.is_video){
          return h("div",{key:f.name,className:"tryon-gallery-item tryon-gallery-video-item"},
            isPlaying&&blobUrl?h("video",{src:blobUrl,className:"tryon-gallery-video",controls:true,autoPlay:true,onEnded:function(){setPlaying(null);}})
            :h("div",{className:"tryon-gallery-video-thumb",onClick:function(){if(blobUrl)setPlaying(f.name);}},
              blobUrl?h("video",{src:blobUrl,className:"tryon-gallery-video-preview",muted:true,preload:"metadata"}):null,
              h("div",{className:"tryon-gallery-play"},"\u25B6")),
            h("div",{className:"tryon-gallery-meta"},
              h("span",{className:"tryon-gallery-name"},f.name.replace(/^\d{8}_\d{6}_/,"").replace(/\.[^.]+$/,"")),
              h("span",{className:"tryon-gallery-size"},(f.size<1048576?(f.size/1024).toFixed(1)+" KB":(f.size/1048576).toFixed(1)+" MB"))));
        }
        var imgSrc=blobUrl||f.url;
        return h("div",{key:f.name,className:"tryon-gallery-item",onClick:function(){onSelect(f);}},
          h("img",{src:imgSrc,alt:f.name,className:"tryon-gallery-img",loading:"lazy"}),
          h("div",{className:"tryon-gallery-meta"},
            h("span",{className:"tryon-gallery-name"},f.name.replace(/^\d{8}_\d{6}_/,"").replace(/\.[^.]+$/,"")),
            h("span",{className:"tryon-gallery-size"},(f.size<1048576?(f.size/1024).toFixed(1)+" KB":(f.size/1048576).toFixed(1)+" MB"))));
      })),
      files.length>8&&h("div",{className:"tryon-gallery-more"},h("button",{className:"tryon-btn-change",onClick:function(){setExpanded(!expanded);}},expanded?"Show less":"Show all ("+files.length+")")));
  }

  var ITEMS=["shirt","tshirt","pants","jacket","dress","shoes","hat","bag","accessories","other"];

  /* ---------- ResultCard ---------- */
  function ResultCard(props) {
    var view=props.view,label=props.label,result=props.result,garmentUrl=props.garmentUrl;
    var vLoad=props.videoLoading,vResult=props.videoResult,onVideo=props.onVideo;
    var _mode=useState(null);var mode=_mode[0],setMode=_mode[1]; // "product" or "tryon"
    var _si=useState(null);var selItem=_si[0],setSelItem=_si[1];
    var _ss=useState(null);var selSource=_ss[0],setSelSource=_ss[1];

    var videoImageUrl=selSource==="garment"?(garmentUrl||result.image_url):result.image_url;

    var modelBtns=function(extra){return h("div",{className:"tryon-model-selector"},
      h("div",{className:"tryon-item-selector-label"},"Choose model:"),
      h("div",{className:"tryon-model-row"},
        h("button",{className:"tryon-btn-model",onClick:function(){onVideo(videoImageUrl,view,selItem||"product","ltx",selSource||"result");setMode(null);setSelItem(null);setSelSource(null);}},
          h("span",{className:"tryon-model-name"},"LTX 2.3 \uD83D\uDD0A"),h("span",{className:"tryon-model-tag"},"+ audio")),
        h("button",{className:"tryon-btn-model",onClick:function(){onVideo(videoImageUrl,view,selItem||"product","cosmos",selSource||"result");setMode(null);setSelItem(null);setSelSource(null);}},
          h("span",{className:"tryon-model-name"},"Cosmos 3"),h("span",{className:"tryon-model-tag"},"higher quality"))));};

    return h("div",{className:"tryon-result-card"},
      h("div",{className:"tryon-result-label"},label),
      h("img",{src:result.image_url,alt:label,className:"tryon-result-img"}),
      h("div",{className:"tryon-result-actions"},
        // Step 1: Mode switch
        !vResult&&!mode&&h("div",{className:"tryon-mode-switch"},
          h("button",{className:"tryon-btn-mode",onClick:function(){setMode("product");}},
            h("span",null,"\uD83C\uDFA5"),h("span",null,"Product video")),
          h("button",{className:"tryon-btn-mode",onClick:function(){setMode("tryon");}},
            h("span",null,"\uD83D\uDCF7"),h("span",null,"Try-on video"))),
        // Product mode: straight to source → model
        mode==="product"&&!vResult&&!selSource&&h("div",{className:"tryon-source-selector"},
          h("div",{className:"tryon-item-selector-label"},"Use which image?"),
          h("div",{className:"tryon-source-options"},
            h("button",{className:"tryon-btn-source",onClick:function(){setSelSource("result");}},
              h("div",{className:"tryon-source-icon"},"\uD83D\uDCF7"),h("span",{className:"tryon-source-name"},"Full image"),h("span",{className:"tryon-source-desc"},"Try-on result")),
            garmentUrl&&h("button",{className:"tryon-btn-source",onClick:function(){setSelSource("garment");}},
              h("div",{className:"tryon-source-icon"},"\uD83C\uDFA5"),h("span",{className:"tryon-source-name"},"Original item"),h("span",{className:"tryon-source-desc"},"Product prompt")),
            h("button",{className:"tryon-btn-source",onClick:function(){setSelSource("crop");}},
              h("div",{className:"tryon-source-icon"},"\u2702\uFE0F"),h("span",{className:"tryon-source-name"},"Crop to item"),h("span",{className:"tryon-source-desc"},"Select area")))),
        mode==="product"&&selSource&&!vResult&&modelBtns(),
        // Try-on mode: source → type → model
        mode==="tryon"&&!vResult&&!selSource&&h("div",{className:"tryon-source-selector"},
          h("div",{className:"tryon-item-selector-label"},"Use which image?"),
          h("div",{className:"tryon-source-options"},
            h("button",{className:"tryon-btn-source",onClick:function(){setSelSource("result");}},
              h("div",{className:"tryon-source-icon"},"\uD83D\uDCF7"),h("span",{className:"tryon-source-name"},"Full image"),h("span",{className:"tryon-source-desc"}, "+ pick item type")),
            garmentUrl&&h("button",{className:"tryon-btn-source",onClick:function(){setSelSource("garment");}},
              h("div",{className:"tryon-source-icon"},"\uD83C\uDFA5"),h("span",{className:"tryon-source-name"},"Original item"),h("span",{className:"tryon-source-desc"},"Product prompt")),
            h("button",{className:"tryon-btn-source",onClick:function(){setSelSource("crop");}},
              h("div",{className:"tryon-source-icon"},"\u2702\uFE0F"),h("span",{className:"tryon-source-name"},"Crop to item"),h("span",{className:"tryon-source-desc"}, "+ pick item type")))),
        mode==="tryon"&&selSource==="garment"&&!vResult&&modelBtns(),
        mode==="tryon"&&(selSource==="result"||selSource==="crop")&&!vResult&&h("div",{className:"tryon-item-selector"},
          h("div",{className:"tryon-item-selector-label"},"What is the item?"),
          h("div",{className:"tryon-item-pills"},ITEMS.map(function(item){
            return h("button",{key:item,className:"tryon-pill-xs",onClick:function(){setSelItem(item);}},item);
          }))),
        mode==="tryon"&&selItem&&selSource&&selSource!=="garment"&&!vResult&&modelBtns(),
        // Loading + result
        vLoad&&h("div",{className:"tryon-video-loading"},h("span",{className:"tryon-spinner-sm"})," Generating video..."),
        vResult&&h("div",{className:"tryon-video-result"},
          h("div",{className:"tryon-video-model-tag"},vResult.model==="cosmos"?"Cosmos 3 Super":"LTX 2.3 Quality \uD83D\uDD0A"),
          h("video",{src:vResult.video_url,controls:true,className:"tryon-video-player"}),
          h("a",{href:vResult.video_url,target:"_blank",rel:"noreferrer",className:"tryon-video-download"}, "\u2B07 Download video"))));
  }

  /* ---------- Main ---------- */
  function TryOnPlugin() {
    var _g=useState("female");var gender=_g[0],setGender=_g[1];
    var _f=useState(null);var file=_f[0],setFile=_f[1];
    var _p=useState(null);var preview=_p[0],setPreview=_p[1];
    var _cf=useState(null);var croppedFile=_cf[0],setCroppedFile=_cf[1];
    var _sc=useState(false);var showCrop=_sc[0],setShowCrop=_sc[1];
    var _pf=useState(null);var personFile=_pf[0],setPersonFile=_pf[1];
    var _pp=useState(null);var personPreview=_pp[0],setPersonPreview=_pp[1];
    var _vw=useState(["closeup","fullbody"]);var views=_vw[0],setViews=_vw[1];
    var _ctx=useState("");var context=_ctx[0],setContext=_ctx[1];
    var _ld=useState(false);var loading=_ld[0],setLoading=_ld[1];
    var _res=useState(null);var results=_res[0],setResults=_res[1];
    var _err=useState(null);var error=_err[0],setError=_err[1];
    var _do=useState(false);var dragOver=_do[0],setDragOver=_do[1];
    var _pd=useState(false);var personDragOver=_pd[0],setPersonDragOver=_pd[1];
    var _vl=useState({});var videoLoading=_vl[0],setVideoLoading=_vl[1];
    var _vr=useState({});var videoResult=_vr[0],setVideoResult=_vr[1];
    var _gk=useState(0);var galleryKey=_gk[0],setGalleryKey=_gk[1];
    var _gs=useState(null);var gallerySel=_gs[0],setGallerySel=_gs[1];
    var _vi=useState(null);var videoItem=_vi[0],setVideoItem=_vi[1]; // {imageUrl, viewKey}
    var fRef=useRef(null),pRef=useRef(null);

    var handleFile=useCallback(function(f){if(!f||!f.type.startsWith("image/")){setError("Please upload an image file");return;}setFile(f);setPreview(URL.createObjectURL(f));setCroppedFile(null);setShowCrop(true);setResults(null);setError(null);},[]);
    var handleCrop=useCallback(function(c){setShowCrop(false);if(c){setCroppedFile(c);setPreview(URL.createObjectURL(c));}},[]);
    var handlePerson=useCallback(function(f){if(!f||!f.type.startsWith("image/")){setError("Please upload an image file");return;}setPersonFile(f);setPersonPreview(URL.createObjectURL(f));setError(null);},[]);
    var onDrop=useCallback(function(e){e.preventDefault();setDragOver(false);handleFile(e.dataTransfer.files[0]);},[handleFile]);
    var onDragOver=useCallback(function(e){e.preventDefault();setDragOver(true);},[]);
    var onDragLeave=useCallback(function(){setDragOver(false);},[]);
    var onFileInput=useCallback(function(e){handleFile(e.target.files[0]);},[handleFile]);
    var onPersonDrop=useCallback(function(e){e.preventDefault();setPersonDragOver(false);handlePerson(e.dataTransfer.files[0]);},[handlePerson]);
    var onPersonDragOver=useCallback(function(e){e.preventDefault();setPersonDragOver(true);},[]);
    var onPersonDragLeave=useCallback(function(){setPersonDragOver(false);},[]);
    var onPersonFileInput=useCallback(function(e){handlePerson(e.target.files[0]);},[handlePerson]);
    var toggleView=useCallback(function(v){setViews(function(p){if(p.includes(v)){return p.length===1?p:p.filter(function(x){return x!==v;});}return p.concat([v]);});},[]);

    var runTryOn=useCallback(async function(){
      var g=croppedFile||file;if(!g)return;
      if(gender==="custom"&&!personFile){setError("Please upload a person image");return;}
      if(views.length===0){setError("Select at least one view");return;}
      setLoading(true);setError(null);setResults(null);
      try{
        var fd=new FormData();fd.append("file",g);fd.append("person",gender);fd.append("views",views.join(","));
        if(context.trim())fd.append("context",context.trim());
        if(gender==="custom"&&personFile)fd.append("person_file",personFile);
        var r=await fetch(API+"/tryon",{method:"POST",headers:authHeaders(),body:fd});
        var d=await r.json();if(!r.ok)throw new Error(d.detail||"Try-on failed");
        setResults(d.results);setGalleryKey(function(k){return k+1;});
      }catch(e){setError(e.message);}finally{setLoading(false);}
    },[file,croppedFile,gender,personFile,views,context]);

    // Product video prompts — for original garment images (standalone item shots)
    var ITEM_PROMPTS={
      shirt:"Professional product video shoot of this shirt. Clean studio background, multiple camera angles slowly rotating around the shirt. The garment must remain visually identical to the original. Focus on fabric texture, collar detail, and color accuracy. Commercial fashion photography style.",
      tshirt:"Professional product video shoot of this t-shirt. Clean studio background, smooth camera orbit showing the print, neckline and fit. The garment must remain visually identical to the original. Focus on fabric drape and print quality. E-commerce product showcase style.",
      pants:"Professional product video shoot of these pants. Clean background, camera pans from waist to ankle showing the full silhouette. The garment must remain visually identical to the original. Focus on cut, fabric drape, and fit. Fashion catalog style.",
      jacket:"Professional product video shoot of this jacket. Clean background, camera rotates to show collar, zipper and material texture. The garment must remain visually identical to the original. Focus on structure and premium feel. High-end fashion editorial style.",
      dress:"Professional product video shoot of this dress. Clean background, smooth camera movement showing the full silhouette and fabric flow. The garment must remain visually identical to the original. Focus on cut, pattern, and elegance. Luxury fashion showcase style.",
      shoes:"Professional product video shoot of these shoes. Clean background, camera orbits showing sole, laces, and material from multiple angles. The shoes must remain visually identical to the original. Focus on craftsmanship and detail. High-end footwear commercial style.",
      hat:"Professional product video shoot of this hat. Clean background, camera slowly pans around showing the shape, brim, and material. The hat must remain visually identical to the original. Focus on construction and texture. Fashion accessory showcase style.",
      bag:"Professional product video shoot of this bag. Clean background, camera shows the bag from multiple angles, highlighting straps, hardware and material. The bag must remain visually identical to the original. Focus on luxury details and craftsmanship. Premium accessory commercial style.",
      accessories:"Professional product video shoot of these accessories. Clean background, close-up camera movements highlighting each piece, material shine and detail. The accessories must remain visually identical to the original. Jewelry/accessory commercial style.",
      other:"Professional product video shoot of this item. Clean background, smooth camera movement showing the product from multiple angles. The item must remain visually identical to the original. Commercial product showcase style."
    };

    // Try-on video prompts — for generated images (person wearing the item)
    var TRYON_PROMPTS={
      shirt:"Product video of the person wearing this exact shirt in a lifestyle setting. Preserve the shirt's color, pattern, collar style, and fabric texture precisely. Camera slowly pans across showing the shirt details and how it fits naturally. The garment must remain visually identical to the original image.",
      tshirt:"Product video of the person wearing this exact t-shirt in a lifestyle setting. Preserve the t-shirt's print, color, neckline, and fabric drape precisely. Camera moves naturally showing the t-shirt fit and details. The garment must remain visually identical to the original image.",
      pants:"Full-body video of the person wearing these exact pants in a lifestyle setting. Preserve the pants' cut, color, fabric texture, and fit precisely. Camera pans to show the pants silhouette and drape. The garment must remain visually identical to the original image.",
      jacket:"Video of the person wearing this exact jacket in a lifestyle setting. Preserve the jacket's color, collar, zipper, material texture, and structure precisely. Camera shows the jacket from natural angles. The garment must remain visually identical to the original image.",
      dress:"Full-body video of the person wearing this exact dress in a lifestyle setting. Preserve the dress's color, pattern, cut, fabric flow, and length precisely. Camera captures the dress silhouette and movement. The garment must remain visually identical to the original image.",
      shoes:"Video focusing on the person's shoes in a lifestyle setting. Preserve the shoes' exact color, material, sole design, and style precisely. Camera focuses on the shoes from natural angles. The shoes must remain visually identical to the original image.",
      hat:"Video of the person wearing this exact hat in a lifestyle setting. Preserve the hat's shape, color, material, brim style, and how it sits precisely. Camera shows the hat from natural angles. The hat must remain visually identical to the original image.",
      bag:"Video focusing on the person's bag in a lifestyle setting. Preserve the bag's exact color, material, straps, hardware, and shape precisely. Camera shows the bag details naturally. The bag must remain visually identical to the original image.",
      accessories:"Video highlighting the accessories in a lifestyle setting. Preserve each accessory's exact appearance, material, and shine precisely. Camera focuses on the accessory details naturally. The accessories must remain visually identical to the original image.",
      other:"Product video of the person wearing the garment in a lifestyle setting. Preserve all visual details exactly as shown. Camera gently pans to showcase the outfit. The garment must remain visually identical to the original image."
    };

    var genVideo=useCallback(async function(imageUrl,viewKey,itemType,modelType,imageSource){
      // If source is garment (original item), convert the uploaded garment file to base64
      if(imageSource==="garment"&&(file||croppedFile)){
        var srcFile=croppedFile||file;
        imageUrl=await new Promise(function(resolve){
          var reader=new FileReader();
          reader.onload=function(){resolve(reader.result);};
          reader.readAsDataURL(srcFile);
        });
      }
      setVideoLoading(function(p){var n={};for(var k in p)n[k]=p[k];n[viewKey]=true;return n;});
      setVideoResult(function(p){var n={};for(var k in p)n[k]=p[k];n[viewKey]=null;return n;});
      var promptSet=(imageSource==="product"||imageSource==="garment")?ITEM_PROMPTS:TRYON_PROMPTS;
      var prompt=promptSet[itemType]||promptSet.other;
      try{
        var r=await fetch(API+"/video",{method:"POST",headers:{"Content-Type":"application/json","X-Hermes-Session-Token":window.__HERMES_SESSION_TOKEN__||""},
          body:JSON.stringify({image_url:imageUrl,prompt:prompt,model:modelType||"ltx"})});
        var d=await r.json();if(!r.ok)throw new Error(d.detail||"Video failed");
        setVideoResult(function(p){var n={};for(var k in p)n[k]=p[k];n[viewKey]=d;return n;});
        setGalleryKey(function(k){return k+1;});
      }catch(e){setError("Video: "+e.message);}
      finally{setVideoLoading(function(p){var n={};for(var k in p)n[k]=p[k];n[viewKey]=false;return n;});}
    },[]);

    var reset=useCallback(function(){setFile(null);setPreview(null);setCroppedFile(null);setShowCrop(false);setPersonFile(null);setPersonPreview(null);setResults(null);setError(null);setContext("");setVideoLoading({});setVideoResult({});},[]);
    var changeGender=useCallback(function(g){setGender(g);if(g!=="custom"){setPersonFile(null);setPersonPreview(null);}setResults(null);setError(null);},[]);
    var selectGallery=useCallback(function(f){
      if(f.is_video){window.open(f.url,"_blank");return;}
      // Use original_url if available (public fal.media URL), otherwise use local url
      var imageUrl=f.original_url||f.url;
      setGallerySel({...f,imageUrl:imageUrl});
      setResults(null);setError(null);
      setVideoResult(function(p){var n={};for(var k in p)n[k]=p[k];n._gallery=null;return n;});
      setVideoItem(null);
    },[]);

    return h("div",{className:"tryon-plugin"},
      h("div",{className:"tryon-header"},h("h2",{className:"tryon-title"},h("span",{className:"tryon-title-accent"},"hermes")," try-on"),h("p",{className:"tryon-subtitle"},"UPLOAD A GARMENT TO SEE HOW IT LOOKS")),
      h("div",{className:"tryon-gender-row"},h("span",{className:"tryon-gender-label"},"Model:"),h("div",{className:"tryon-pills"},
        h("button",{className:"tryon-pill"+(gender==="female"?" active":""),onClick:function(){changeGender("female");}},"\u2640 Female"),
        h("button",{className:"tryon-pill"+(gender==="male"?" active":""),onClick:function(){changeGender("male");}},"\u2642 Male"),
        h("button",{className:"tryon-pill"+(gender==="custom"?" active":""),onClick:function(){changeGender("custom");}},"\uD83D\uDCF7 My photo"))),
      gender==="custom"&&!personPreview&&h("div",{className:"tryon-dropzone tryon-person-drop"+(personDragOver?" drag-over":""),onDrop:onPersonDrop,onDragOver:onPersonDragOver,onDragLeave:onPersonDragLeave,onClick:function(){pRef.current&&pRef.current.click();}},
        h("div",{className:"tryon-dropicon"},"\uD83D\uDDBC\uFE0F"),h("p",{className:"tryon-droptext"},"Drop your photo here"),h("p",{className:"tryon-droplink"},"or click to browse"),h("input",{ref:pRef,type:"file",accept:"image/*",style:{display:"none"},onChange:onPersonFileInput})),
      gender==="custom"&&personPreview&&h("div",{className:"tryon-preview-card tryon-person-preview"},h("div",{className:"tryon-preview-label"},"Your photo"),h("img",{src:personPreview,alt:"Person",className:"tryon-preview-img"}),h("div",{className:"tryon-preview-actions"},h("button",{className:"tryon-btn-change",onClick:function(){setPersonFile(null);setPersonPreview(null);}},"Change photo"))),
      showCrop&&preview&&h(CropTool,{imageSrc:preview,onCrop:handleCrop}),
      !showCrop&&!preview&&h("div",{className:"tryon-dropzone"+(dragOver?" drag-over":""),onDrop:onDrop,onDragOver:onDragOver,onDragLeave:onDragLeave,onClick:function(){fRef.current&&fRef.current.click();}},
        h("div",{className:"tryon-dropicon"},"\uD83D\uDCC5"),h("p",{className:"tryon-droptext"},"Drag & drop a garment image here"),h("p",{className:"tryon-droplink"},"or click to browse"),h("input",{ref:fRef,type:"file",accept:"image/*",style:{display:"none"},onChange:onFileInput})),
      !showCrop&&preview&&h("div",{className:"tryon-preview-card"},h("div",{className:"tryon-preview-label"},"Garment",croppedFile&&h("span",{className:"tryon-cropped-badge"}," \u2713 cropped")),h("img",{src:preview,alt:"Garment",className:"tryon-preview-img"}),h("div",{className:"tryon-preview-actions"},h("button",{className:"tryon-btn-change",onClick:function(){setShowCrop(true);}},"Re-crop"),h("button",{className:"tryon-btn-change",onClick:reset},"Change image"))),
      !showCrop&&preview&&!results&&h("div",{className:"tryon-options"},
        h("div",{className:"tryon-view-row"},h("span",{className:"tryon-gender-label"},"Views:"),h("div",{className:"tryon-pills"},h("button",{className:"tryon-pill-sm"+(views.includes("closeup")?" active":""),onClick:function(){toggleView("closeup");}},"Close-up"),h("button",{className:"tryon-pill-sm"+(views.includes("fullbody")?" active":""),onClick:function(){toggleView("fullbody");}},"Full body"))),
        h("div",{className:"tryon-context-row"},h("input",{type:"text",className:"tryon-context-input",placeholder:"Optional: material, size, fit, color...",value:context,onChange:function(e){setContext(e.target.value);}}))),
      !showCrop&&preview&&!results&&h("div",{className:"tryon-run-row"},h("button",{className:"tryon-btn-run",onClick:runTryOn,disabled:loading||(gender==="custom"&&!personFile)||views.length===0},loading?h("span",{className:"tryon-spinner"}):null,loading?" Generating...":"Try it on")),
      // Results with video button
      results&&h("div",{className:"tryon-results"},
        h("div",{className:"tryon-results-grid "+(results.closeup&&results.fullbody?"two-col":"one-col")},
          results.closeup&&h(ResultCard,{view:"closeup",label:"Close-up",result:results.closeup,garmentUrl:preview,videoLoading:videoLoading.closeup,videoResult:videoResult.closeup,onVideo:genVideo}),
          results.fullbody&&h(ResultCard,{view:"fullbody",label:"Full body",result:results.fullbody,garmentUrl:preview,videoLoading:videoLoading.fullbody,videoResult:videoResult.fullbody,onVideo:genVideo})),
        h("div",{className:"tryon-results-actions"},h("button",{className:"tryon-btn-change",onClick:reset},"Try another garment"))),

      // Gallery selection — full preview with video button
      gallerySel&&h("div",{className:"tryon-gallery-sel"},
        h("div",{className:"tryon-gallery-sel-header"},
          h("span",{className:"tryon-gallery-sel-title"},gallerySel.name?gallerySel.name.replace(/^\d{8}_\d{6}_/,"").replace(/\.[^.]+$/,""):"Image"),
          h("button",{className:"tryon-btn-change",onClick:function(){setGallerySel(null);}},"Close")),
        h("img",{src:gallerySel.url,alt:"Gallery image",className:"tryon-gallery-sel-img"}),
        h("div",{className:"tryon-gallery-sel-actions"},
          !videoResult._gallery&&!videoItem&&h("button",{className:"tryon-btn-video-lg",onClick:function(){setVideoItem({imageUrl:gallerySel.url,viewKey:"_gallery"});}},
            "\uD83C\uDFAC"," Generate video"),
          videoItem&&!videoResult._gallery&&!videoItem.item&&h("div",{className:"tryon-item-selector-lg"},
            h("div",{className:"tryon-item-selector-label"},"What should the video focus on?"),
            h("div",{className:"tryon-item-pills"},
              ITEMS.map(function(item){
                return h("button",{key:item,className:"tryon-pill-sm",onClick:function(){setVideoItem({imageUrl:videoItem.imageUrl,viewKey:videoItem.viewKey,item:item});}},item);
              }))),
          videoItem&&!videoResult._gallery&&videoItem.item&&h("div",{className:"tryon-model-selector-lg"},
            h("div",{className:"tryon-item-selector-label"},"Choose model:"),
            h("div",{className:"tryon-model-row"},
              h("button",{className:"tryon-btn-model-lg",onClick:function(){genVideo(videoItem.imageUrl,videoItem.viewKey,videoItem.item,"ltx");setVideoItem(null);}},
                h("span",{className:"tryon-model-name"},"LTX 2.3 \uD83D\uDD0A"),
                h("span",{className:"tryon-model-tag"},"+ audio")),
              h("button",{className:"tryon-btn-model-lg",onClick:function(){genVideo(videoItem.imageUrl,videoItem.viewKey,videoItem.item,"cosmos");setVideoItem(null);}},
                h("span",{className:"tryon-model-name"},"Cosmos 3"),
                h("span",{className:"tryon-model-tag"},"higher quality")))),
          videoLoading._gallery&&h("div",{className:"tryon-video-loading"},h("span",{className:"tryon-spinner"})," Generating 5s video..."),
          videoResult._gallery&&h("div",{className:"tryon-video-result"},
            h("video",{src:videoResult._gallery.video_url,controls:true,className:"tryon-video-player"}),
            h("a",{href:videoResult._gallery.video_url,target:"_blank",rel:"noreferrer",className:"tryon-video-download"}, "\u2B07 Download video")))),

      h(Gallery,{key:galleryKey,onSelect:selectGallery}),
      h("div",{className:"tryon-footer"},h("a",{href:"/",className:"tryon-back"},"\u2190 Back to dashboard")));
  }

  if(window.__HERMES_PLUGINS__&&typeof window.__HERMES_PLUGINS__.register==="function"){window.__HERMES_PLUGINS__.register("tryon",TryOnPlugin);}
})();
